import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Everything that can go wrong in ``ImageDownloader``, as one typed
/// error instead of status codes and `URLError`s leaking into views.
public enum ImageDownloadError: Error, Sendable, Equatable {
    /// The server answered with a non-2xx status.
    case http(statusCode: Int)
    /// The server answered 2xx, but the `Content-Type` was not an
    /// image — typically an HTML error page served with a 200.
    case invalidContentType(String)
    /// The server answered 2xx with no bytes at all.
    case emptyResponse
    /// The transport itself failed (offline, timeout, DNS, …).
    case transport(String)

    /// Whether another attempt could plausibly succeed: rate limits,
    /// server errors, and transport failures are transient; other
    /// 4xx statuses and malformed 2xx answers will fail the same way.
    public var isRetryable: Bool {
        switch self {
        case .http(let statusCode):
            return statusCode == 429 || statusCode >= 500
        case .transport:
            return true
        case .invalidContentType, .emptyResponse:
            return false
        }
    }
}

/// Downloads image data with an ``AsyncCache`` in front of the network.
///
/// Built from the kit's own modules: `AsyncCache` holds the bytes
/// (with its TTL), `Retry` rides out transient failures, and the
/// transport is the same injectable ``APITransport`` ``APIClient``
/// uses, so tests run against a stub.
///
/// Concurrent requests for the same URL coalesce into one download —
/// a list where ten cells show the same avatar makes one network
/// call, not ten. Failures are never cached, so a later request
/// retries instead of replaying an old error.
///
/// ```swift
/// let downloader = ImageDownloader()
///
/// let data = try await downloader.data(for: avatarURL)
/// image = UIImage(data: data)
///
/// await downloader.prefetch(upcomingURLs)   // warm the cache early
/// ```
public actor ImageDownloader {
    private struct InFlight {
        let id: UUID
        let task: Task<Data, Error>
    }

    private let cache: AsyncCache<URL, Data>
    private let transport: any APITransport
    private let retryPolicy: RetryPolicy
    private let cacheTTL: TimeInterval?
    private var inFlight: [URL: InFlight] = [:]

    /// Creates a downloader.
    /// - Parameters:
    ///   - cache: Byte cache in front of the network. Share one
    ///     instance across downloaders to share cached images.
    ///   - transport: Network layer; inject a stub in tests.
    ///   - retryPolicy: Backoff for transient failures.
    ///   - cacheTTL: Lifetime for downloaded images; `nil` uses the
    ///     cache's own default TTL.
    public init(
        cache: AsyncCache<URL, Data> = AsyncCache(defaultTTL: 3600),
        transport: any APITransport = URLSessionTransport(),
        retryPolicy: RetryPolicy = .default,
        cacheTTL: TimeInterval? = nil
    ) {
        self.cache = cache
        self.transport = transport
        self.retryPolicy = retryPolicy
        self.cacheTTL = cacheTTL
    }

    /// Returns the image data for a URL: from cache when fresh,
    /// shared with any identical download already in flight, or
    /// downloaded (with retries) and then cached.
    public func data(for url: URL) async throws -> Data {
        if let cached = await cache.value(forKey: url) {
            return cached
        }
        // No suspension between the cache miss and this check, so
        // exactly one caller creates the download task.
        if let existing = inFlight[url] {
            return try await existing.task.value
        }

        let cache = self.cache
        let transport = self.transport
        let retryPolicy = self.retryPolicy
        let cacheTTL = self.cacheTTL
        let task = Task {
            let data = try await Self.download(
                url,
                transport: transport,
                retryPolicy: retryPolicy
            )
            await cache.set(data, forKey: url, ttl: cacheTTL)
            return data
        }
        let id = UUID()
        inFlight[url] = InFlight(id: id, task: task)

        do {
            let data = try await task.value
            if inFlight[url]?.id == id {
                inFlight[url] = nil
            }
            return data
        } catch {
            if inFlight[url]?.id == id {
                inFlight[url] = nil
            }
            throw error
        }
    }

    /// The cached data for a URL, or `nil` — never touches the
    /// network. Useful for showing a placeholder only when the
    /// image is not already on hand.
    public func cachedData(for url: URL) async -> Data? {
        await cache.value(forKey: url)
    }

    /// Downloads URLs into the cache ahead of time, concurrently.
    /// Failures are ignored — prefetching is best-effort, and the
    /// real request will surface any error when it happens.
    public func prefetch(_ urls: [URL]) async {
        await withTaskGroup(of: Void.self) { group in
            for url in Set(urls) {
                group.addTask {
                    _ = try? await self.data(for: url)
                }
            }
        }
    }

    /// Drops one cached image, e.g. after the user changes it.
    public func removeCachedData(for url: URL) async {
        await cache.removeValue(forKey: url)
    }

    /// Drops every cached image, e.g. on logout or memory pressure.
    public func removeAllCachedData() async {
        await cache.removeAll()
    }

    private static func download(
        _ url: URL,
        transport: any APITransport,
        retryPolicy: RetryPolicy
    ) async throws -> Data {
        try await Retry.run(
            policy: retryPolicy,
            shouldRetry: { ($0 as? ImageDownloadError)?.isRetryable == true }
        ) {
            var request = URLRequest(url: url)
            request.setValue("image/*", forHTTPHeaderField: "Accept")

            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.send(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as APIError {
                throw ImageDownloadError.transport(String(describing: error))
            } catch {
                throw ImageDownloadError.transport(String(describing: error))
            }

            guard (200..<300).contains(response.statusCode) else {
                throw ImageDownloadError.http(statusCode: response.statusCode)
            }
            if let contentType = response.value(forHTTPHeaderField: "Content-Type") {
                let mediaType = contentType.lowercased()
                guard mediaType.hasPrefix("image/")
                    || mediaType.hasPrefix("application/octet-stream")
                else {
                    throw ImageDownloadError.invalidContentType(contentType)
                }
            }
            guard !data.isEmpty else {
                throw ImageDownloadError.emptyResponse
            }
            return data
        }
    }
}
