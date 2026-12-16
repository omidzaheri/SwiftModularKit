import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// HTTP methods an ``Endpoint`` can use.
///
/// `isIdempotent` follows RFC 9110: repeating an idempotent request has
/// the same intended effect as sending it once, which is exactly what
/// makes it safe for ``APIClient`` to retry automatically.
public enum HTTPMethod: String, Sendable, Equatable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case patch = "PATCH"
    case delete = "DELETE"
    case head = "HEAD"

    public var isIdempotent: Bool {
        switch self {
        case .get, .put, .delete, .head: return true
        case .post, .patch: return false
        }
    }
}

/// A single `name=value` query parameter on an ``Endpoint``.
public struct QueryItem: Sendable, Equatable {
    public let name: String
    public let value: String?

    public init(_ name: String, _ value: String?) {
        self.name = name
        self.value = value
    }
}

/// A typed description of one API call: where it goes, what it sends,
/// and the `Decodable` type it returns.
///
/// Defining endpoints as values keeps call sites free of URL strings
/// and manual decoding:
///
/// ```swift
/// struct User: Decodable, Sendable { let id: Int; let name: String }
///
/// extension Endpoint where Response == User {
///     static func user(id: Int) -> Endpoint<User> {
///         Endpoint(path: "users/\(id)")
///     }
/// }
///
/// let user = try await client.send(.user(id: 42))
/// ```
public struct Endpoint<Response: Decodable & Sendable>: Sendable {
    public let method: HTTPMethod
    /// Path relative to the client's base URL, e.g. `"users/42"`.
    public let path: String
    public let query: [QueryItem]
    public let headers: [String: String]
    public let body: Data?
    /// Overrides the retry default for this endpoint. `nil` (the
    /// default) retries only idempotent methods; set `true` for a
    /// `POST` the server deduplicates (e.g. with an idempotency key),
    /// or `false` to never retry this call.
    public let isRetryable: Bool?

    public init(
        method: HTTPMethod = .get,
        path: String,
        query: [QueryItem] = [],
        headers: [String: String] = [:],
        body: Data? = nil,
        isRetryable: Bool? = nil
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
        self.isRetryable = isRetryable
    }

    /// An endpoint whose body is a JSON-encoded value. Sets
    /// `Content-Type: application/json` unless already provided.
    public static func json<Body: Encodable & Sendable>(
        method: HTTPMethod = .post,
        path: String,
        query: [QueryItem] = [],
        headers: [String: String] = [:],
        body: Body,
        isRetryable: Bool? = nil,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> Endpoint<Response> {
        var headers = headers
        if headers["Content-Type"] == nil {
            headers["Content-Type"] = "application/json"
        }
        return Endpoint(
            method: method,
            path: path,
            query: query,
            headers: headers,
            body: try encoder.encode(body),
            isRetryable: isRetryable
        )
    }

    /// Whether ``APIClient`` may retry this endpoint after a
    /// transient failure.
    public var allowsRetry: Bool {
        isRetryable ?? method.isIdempotent
    }
}

/// The response type for endpoints that return no content (e.g. a
/// `204 No Content` delete). Also accepts an empty `200` body.
public struct EmptyResponse: Decodable, Sendable, Equatable {
    public init() {}
}

/// Everything that can go wrong in ``APIClient``, as one typed error
/// instead of a mix of `URLError`, status codes, and decoding errors
/// leaking into feature code.
public enum APIError: Error, Sendable {
    /// The endpoint path could not be resolved against the base URL.
    case invalidURL(path: String)
    /// The server answered with a non-2xx status. The raw body is
    /// kept so callers can decode their own error payload.
    case http(statusCode: Int, body: Data)
    /// A 2xx body did not decode into the endpoint's response type.
    case decoding(String)
    /// The transport itself failed (offline, timeout, DNS, …).
    case transport(String)

    /// Whether another attempt could plausibly succeed: rate limits,
    /// server errors, and transport failures are transient; other
    /// 4xx statuses and decoding failures will fail the same way.
    public var isRetryable: Bool {
        switch self {
        case .http(let statusCode, _):
            return statusCode == 429 || statusCode >= 500
        case .transport:
            return true
        case .invalidURL, .decoding:
            return false
        }
    }
}

/// The network layer ``APIClient`` sends through. Injectable so tests
/// (and previews) run against a stub instead of the network.
public protocol APITransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// ``APITransport`` backed by `URLSession` — the production default.
public struct URLSessionTransport: APITransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.transport("Response was not an HTTP response")
        }
        return (data, httpResponse)
    }
}

/// A small typed API client built on ``Retry``.
///
/// One client owns the base URL, default headers, an optional bearer
/// token provider (read fresh per attempt, so a refreshed token is
/// picked up on retry — pair it with ``Keychain``), and the retry
/// policy. Transient failures (429, 5xx, transport errors) are
/// retried with exponential backoff, but only for idempotent
/// endpoints unless the endpoint opts in — a `POST` is never silently
/// sent twice.
///
/// ```swift
/// let client = APIClient(
///     baseURL: URL(string: "https://api.example.com/v1")!,
///     tokenProvider: { try? keychain.string(forKey: "accessToken") }
/// )
/// let user = try await client.send(.user(id: 42))
/// ```
public struct APIClient: Sendable {
    public let baseURL: URL
    private let transport: any APITransport
    private let retryPolicy: RetryPolicy
    private let defaultHeaders: [String: String]
    private let tokenProvider: @Sendable () async -> String?
    private let decoder: @Sendable () -> JSONDecoder

    public init(
        baseURL: URL,
        transport: any APITransport = URLSessionTransport(),
        retryPolicy: RetryPolicy = .default,
        defaultHeaders: [String: String] = [:],
        tokenProvider: @escaping @Sendable () async -> String? = { nil },
        decoder: @escaping @Sendable () -> JSONDecoder = { JSONDecoder() }
    ) {
        self.baseURL = baseURL
        self.transport = transport
        self.retryPolicy = retryPolicy
        self.defaultHeaders = defaultHeaders
        self.tokenProvider = tokenProvider
        self.decoder = decoder
    }

    /// Sends an endpoint and decodes its response, retrying transient
    /// failures according to the client's policy.
    public func send<Response>(_ endpoint: Endpoint<Response>) async throws -> Response {
        try await Retry.run(
            policy: retryPolicy,
            shouldRetry: { error in
                endpoint.allowsRetry
                    && (error as? APIError)?.isRetryable == true
            }
        ) {
            try await perform(endpoint)
        }
    }

    private func perform<Response>(_ endpoint: Endpoint<Response>) async throws -> Response {
        let request = try await makeRequest(endpoint)

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError.transport(String(describing: error))
        }

        guard (200..<300).contains(response.statusCode) else {
            throw APIError.http(statusCode: response.statusCode, body: data)
        }

        if Response.self == Data.self, let raw = data as? Response {
            return raw
        }
        // An empty body (204, or a bare 200) decodes as an empty
        // object so `EmptyResponse` endpoints just work.
        let payload = data.isEmpty ? Data("{}".utf8) : data
        do {
            return try decoder().decode(Response.self, from: payload)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    private func makeRequest<Response>(_ endpoint: Endpoint<Response>) async throws -> URLRequest {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL(path: endpoint.path)
        }
        let basePath = components.path.hasSuffix("/")
            ? String(components.path.dropLast())
            : components.path
        let endpointPath = endpoint.path.hasPrefix("/")
            ? endpoint.path
            : "/" + endpoint.path
        components.path = basePath + endpointPath
        if !endpoint.query.isEmpty {
            components.queryItems = endpoint.query.map {
                URLQueryItem(name: $0.name, value: $0.value)
            }
        }
        guard let url = components.url else {
            throw APIError.invalidURL(path: endpoint.path)
        }

        var request = URLRequest(url: url)
        request.httpMethod = endpoint.method.rawValue
        request.httpBody = endpoint.body
        for (field, value) in defaultHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        for (field, value) in endpoint.headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if let token = await tokenProvider() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
