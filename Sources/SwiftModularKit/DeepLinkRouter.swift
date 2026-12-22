import Foundation

/// The result of matching a URL against a registered route pattern:
/// which pattern matched, the path parameters it captured, and the
/// query items that rode along.
public struct DeepLinkMatch: Sendable, Equatable {
    /// The registered pattern that matched, e.g. `"recipes/:id"`.
    public let pattern: String
    /// Values captured by `:name` and `*name` segments, percent-decoded.
    public let parameters: [String: String]
    /// Query items by name. When a name repeats, the first value wins,
    /// so a later duplicate can never silently override the original.
    public let queryItems: [String: String]
    /// The URL that was routed, unchanged.
    public let url: URL

    public init(
        pattern: String,
        parameters: [String: String],
        queryItems: [String: String],
        url: URL
    ) {
        self.pattern = pattern
        self.parameters = parameters
        self.queryItems = queryItems
        self.url = url
    }

    /// A captured path parameter, e.g. `match.parameter("id")`.
    public func parameter(_ name: String) -> String? {
        parameters[name]
    }

    /// A captured path parameter parsed as an `Int`, or `nil` when the
    /// segment is missing or not a number — deep links are untrusted
    /// input, so `"recipes/abc"` must fail here, not crash downstream.
    public func intParameter(_ name: String) -> Int? {
        parameters[name].flatMap(Int.init)
    }

    /// A query item value, e.g. `match.query("source")`.
    public func query(_ name: String) -> String? {
        queryItems[name]
    }

    /// A query item parsed as a `Bool` (`true`/`1`/`yes`, case-insensitive).
    public func boolQuery(_ name: String) -> Bool? {
        guard let raw = queryItems[name]?.lowercased() else { return nil }
        switch raw {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }
}

/// Typed, allowlisted routing for URLs that arrive from outside the app:
/// universal links, push notifications, widgets, QR codes, and the
/// callback URLs AI agents and automation tools hand back.
///
/// Patterns are slash-separated segments:
///
/// - `recipes` — a static segment, matched exactly (case-sensitive)
/// - `:id` — captures one segment into `parameters["id"]`
/// - `*path` — captures the remaining segments, joined with `/`;
///   only allowed as the last segment
///
/// ```swift
/// let router = DeepLinkRouter(
///     allowedSchemes: ["https", "recipin"],
///     allowedHosts: ["recipin.example.com"]
/// )
/// router.register("recipes/:id")
/// router.register("recipes/new")        // static beats :id
/// router.register("search/*query")
///
/// if let match = router.route(url) {
///     switch match.pattern {
///     case "recipes/:id":
///         openRecipe(id: match.intParameter("id"))
///     default:
///         break
///     }
/// }
/// ```
///
/// Both link shapes work with the same patterns: for `http(s)` URLs the
/// host is checked against `allowedHosts` and matching uses the path;
/// for custom schemes the host is treated as the first segment, so
/// `recipin://recipes/42` and `https://recipin.example.com/recipes/42`
/// both match `recipes/:id`.
///
/// When several patterns match, the most specific one wins — static
/// segments beat parameters, parameters beat wildcards — regardless of
/// registration order, so adding a route can never shadow a precise one.
///
/// Security posture: a deep link is untrusted input. Schemes and hosts
/// outside the allowlists never route, percent-encoding is decoded
/// before matching (no `%2F` smuggling a segment past a static check),
/// and unknown URLs return `nil` instead of guessing.
public final class DeepLinkRouter: @unchecked Sendable {
    private enum Segment: Equatable {
        case `static`(String)
        case parameter(String)
        case wildcard(String)

        /// Higher is more specific: static > parameter > wildcard.
        var specificity: Int {
            switch self {
            case .static: return 3
            case .parameter: return 2
            case .wildcard: return 1
            }
        }
    }

    private struct Route {
        let pattern: String
        let segments: [Segment]
    }

    private let lock = NSLock()
    private var routes: [Route] = []

    /// Lowercased schemes that may route. Empty means any scheme.
    public let allowedSchemes: Set<String>
    /// Lowercased hosts that may route over `http(s)`. Empty means any
    /// host. Custom-scheme URLs skip this check because their "host" is
    /// the first path segment, not a server.
    public let allowedHosts: Set<String>

    public init(allowedSchemes: Set<String> = [], allowedHosts: Set<String> = []) {
        self.allowedSchemes = Set(allowedSchemes.map { $0.lowercased() })
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
    }

    /// All registered patterns, in registration order.
    public var patterns: [String] {
        lock.lock()
        defer { lock.unlock() }
        return routes.map(\.pattern)
    }

    /// Registers a pattern. Returns `false` — and registers nothing —
    /// for a pattern that can never be trusted to match as written:
    /// empty, a wildcard that is not the last segment, an empty
    /// parameter name, or the same parameter name twice. Registering
    /// an already-registered pattern is a no-op that returns `true`.
    @discardableResult
    public func register(_ pattern: String) -> Bool {
        guard let segments = Self.parse(pattern: pattern) else { return false }
        lock.lock()
        defer { lock.unlock() }
        if !routes.contains(where: { $0.pattern == pattern }) {
            routes.append(Route(pattern: pattern, segments: segments))
        }
        return true
    }

    /// Removes a previously registered pattern, if present.
    public func unregister(_ pattern: String) {
        lock.lock()
        defer { lock.unlock() }
        routes.removeAll { $0.pattern == pattern }
    }

    /// Routes a URL, or returns `nil` when the scheme/host is not
    /// allowed or no pattern matches.
    public func route(_ url: URL) -> DeepLinkMatch? {
        guard let scheme = url.scheme?.lowercased(),
              allowedSchemes.isEmpty || allowedSchemes.contains(scheme),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }

        let isWeb = scheme == "http" || scheme == "https"
        if isWeb, !allowedHosts.isEmpty {
            guard let host = url.host?.lowercased(),
                  allowedHosts.contains(host)
            else { return nil }
        }

        var pathSegments = Self.split(components.percentEncodedPath)
        if !isWeb, let host = components.percentEncodedHost, !host.isEmpty {
            pathSegments.insert(host.removingPercentEncoding ?? host, at: 0)
        }

        var queryItems: [String: String] = [:]
        for item in components.queryItems ?? [] where queryItems[item.name] == nil {
            queryItems[item.name] = item.value ?? ""
        }

        lock.lock()
        let candidates = routes
        lock.unlock()

        var best: (route: Route, parameters: [String: String])?
        for route in candidates {
            guard let parameters = Self.match(route.segments, against: pathSegments)
            else { continue }
            if let current = best,
               !Self.isMoreSpecific(route.segments, than: current.route.segments) {
                continue
            }
            best = (route, parameters)
        }

        guard let best else { return nil }
        return DeepLinkMatch(
            pattern: best.route.pattern,
            parameters: best.parameters,
            queryItems: queryItems,
            url: url
        )
    }

    /// Routes a URL string, or returns `nil` when it is not a valid
    /// absolute URL or nothing matches.
    public func route(_ string: String) -> DeepLinkMatch? {
        guard let url = URL(string: string), url.scheme != nil else { return nil }
        return route(url)
    }

    /// Whether any registered pattern matches the URL.
    public func canHandle(_ url: URL) -> Bool {
        route(url) != nil
    }

    /// Builds a URL for a pattern — the reverse direction, for sharing,
    /// notifications, and handing a callback link to another tool.
    /// Parameter values are percent-encoded per segment, so a value
    /// containing `/` or `?` can never change the link's structure.
    /// Returns `nil` for an invalid pattern or a missing parameter.
    public func url(
        for pattern: String,
        parameters: [String: String] = [:],
        query: [String: String] = [:],
        scheme: String,
        host: String? = nil
    ) -> URL? {
        guard let segments = Self.parse(pattern: pattern) else { return nil }
        var pathSegments: [String] = []
        for segment in segments {
            switch segment {
            case .static(let value):
                pathSegments.append(value)
            case .parameter(let name):
                guard let value = parameters[name], !value.isEmpty else { return nil }
                pathSegments.append(value)
            case .wildcard(let name):
                guard let value = parameters[name] else { return nil }
                pathSegments.append(contentsOf: value.split(separator: "/").map(String.init))
            }
        }

        // urlPathAllowed leaves "/" unescaped, which would let a
        // parameter value inject extra segments — remove it (and the
        // query/fragment delimiters) so values stay one segment.
        let segmentAllowed = CharacterSet.urlPathAllowed
            .subtracting(CharacterSet(charactersIn: "/?#"))
        let encoded = pathSegments.map {
            $0.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? $0
        }

        var components = URLComponents()
        components.scheme = scheme
        if let host {
            components.host = host
            components.percentEncodedPath = "/" + encoded.joined(separator: "/")
        } else {
            // Custom-scheme shape: first segment is the host, matching
            // how route(_:) reads it back — `recipin://recipes/42`,
            // never `recipin:///recipes/42`.
            components.percentEncodedHost = encoded.first
            let rest = encoded.dropFirst()
            components.percentEncodedPath = rest.isEmpty ? "" : "/" + rest.joined(separator: "/")
        }
        if !query.isEmpty {
            components.queryItems = query
                .sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.url
    }

    // MARK: - Pattern parsing and matching

    private static func parse(pattern: String) -> [Segment]? {
        let rawSegments = pattern.split(separator: "/", omittingEmptySubsequences: true)
        guard !rawSegments.isEmpty else { return nil }

        var segments: [Segment] = []
        var seenNames: Set<String> = []
        for (index, raw) in rawSegments.enumerated() {
            if raw.hasPrefix(":") {
                let name = String(raw.dropFirst())
                guard !name.isEmpty, seenNames.insert(name).inserted else { return nil }
                segments.append(.parameter(name))
            } else if raw.hasPrefix("*") {
                let name = String(raw.dropFirst())
                guard index == rawSegments.count - 1,
                      !name.isEmpty,
                      seenNames.insert(name).inserted
                else { return nil }
                segments.append(.wildcard(name))
            } else {
                segments.append(.static(String(raw)))
            }
        }
        return segments
    }

    /// Splits a percent-encoded path into decoded, non-empty segments.
    /// Decoding before matching means `%2F` inside a segment becomes a
    /// literal `/` in the captured value, never a new segment.
    private static func split(_ percentEncodedPath: String) -> [String] {
        percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { segment in
                let raw = String(segment)
                return raw.removingPercentEncoding ?? raw
            }
    }

    private static func match(
        _ pattern: [Segment],
        against path: [String]
    ) -> [String: String]? {
        var parameters: [String: String] = [:]
        for (index, segment) in pattern.enumerated() {
            switch segment {
            case .static(let value):
                guard index < path.count, path[index] == value else { return nil }
            case .parameter(let name):
                guard index < path.count else { return nil }
                parameters[name] = path[index]
            case .wildcard(let name):
                // A wildcard needs at least one segment to capture;
                // `search/*query` must not swallow bare `search`.
                guard index < path.count else { return nil }
                parameters[name] = path[index...].joined(separator: "/")
                return parameters
            }
        }
        // Without a wildcard the lengths must agree exactly, so
        // `recipes/:id` never matches `recipes/42/edit`.
        return pattern.count == path.count ? parameters : nil
    }

    /// Lexicographic specificity: compare segment by segment, the
    /// first difference decides. Equal specificity keeps the earlier
    /// registration.
    private static func isMoreSpecific(_ lhs: [Segment], than rhs: [Segment]) -> Bool {
        for (left, right) in zip(lhs, rhs) where left.specificity != right.specificity {
            return left.specificity > right.specificity
        }
        return lhs.count > rhs.count
    }
}
