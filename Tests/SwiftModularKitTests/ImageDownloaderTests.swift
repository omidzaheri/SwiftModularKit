import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftModularKit

/// Records every request and replays queued responses in order; the
/// last response repeats if the downloader asks again. An optional
/// delay keeps a download in flight so coalescing can be observed.
private actor StubImageTransport: APITransport {
    struct Outcome: Sendable {
        var statusCode: Int = 200
        var body: String = "png-bytes"
        var contentType: String? = "image/png"
        var delayMilliseconds: Int = 0
    }

    private var outcomes: [Outcome]
    private(set) var requests: [URLRequest] = []

    init(_ outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let outcome = outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
        if outcome.delayMilliseconds > 0 {
            try await Task.sleep(for: .milliseconds(outcome.delayMilliseconds))
        }
        var headers: [String: String] = [:]
        if let contentType = outcome.contentType {
            headers["Content-Type"] = contentType
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: outcome.statusCode,
            httpVersion: nil,
            headerFields: headers
        )!
        return (Data(outcome.body.utf8), response)
    }
}

final class ImageDownloaderTests: XCTestCase {
    private let avatarURL = URL(string: "https://cdn.example.com/avatar.png")!

    private func makeDownloader(transport: StubImageTransport) -> ImageDownloader {
        ImageDownloader(
            transport: transport,
            retryPolicy: RetryPolicy(
                maxAttempts: 3,
                initialDelay: .milliseconds(1),
                maxDelay: .milliseconds(5),
                jitter: 0
            )
        )
    }

    func testDownloadsThenServesFromCache() async throws {
        let transport = StubImageTransport([.init()])
        let downloader = makeDownloader(transport: transport)

        let first = try await downloader.data(for: avatarURL)
        let second = try await downloader.data(for: avatarURL)

        XCTAssertEqual(first, Data("png-bytes".utf8))
        XCTAssertEqual(second, first)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1, "Second call must come from cache")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Accept"), "image/*")
    }

    func testConcurrentRequestsForSameURLCoalesce() async throws {
        let transport = StubImageTransport([.init(delayMilliseconds: 100)])
        let downloader = makeDownloader(transport: transport)

        async let first = downloader.data(for: avatarURL)
        async let second = downloader.data(for: avatarURL)
        async let third = downloader.data(for: avatarURL)
        let results = try await [first, second, third]

        XCTAssertEqual(Set(results).count, 1)
        let count = await transport.requests.count
        XCTAssertEqual(count, 1, "Three waiters, one download")
    }

    func testServerErrorIsRetried() async throws {
        let transport = StubImageTransport([
            .init(statusCode: 503, body: "unavailable", contentType: "text/plain"),
            .init(),
        ])
        let downloader = makeDownloader(transport: transport)

        let data = try await downloader.data(for: avatarURL)

        XCTAssertEqual(data, Data("png-bytes".utf8))
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testNotFoundIsNotRetriedAndNotCached() async {
        let transport = StubImageTransport([
            .init(statusCode: 404, body: "missing", contentType: "text/plain")
        ])
        let downloader = makeDownloader(transport: transport)

        for _ in 0..<2 {
            do {
                _ = try await downloader.data(for: avatarURL)
                XCTFail("Expected ImageDownloadError.http")
            } catch let error as ImageDownloadError {
                XCTAssertEqual(error, .http(statusCode: 404))
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 2, "Failures must not be cached or retried")
    }

    func testNonImageContentTypeIsRejected() async {
        let transport = StubImageTransport([
            .init(body: "<html>oops</html>", contentType: "text/html; charset=utf-8")
        ])
        let downloader = makeDownloader(transport: transport)

        do {
            _ = try await downloader.data(for: avatarURL)
            XCTFail("Expected ImageDownloadError.invalidContentType")
        } catch let error as ImageDownloadError {
            XCTAssertEqual(error, .invalidContentType("text/html; charset=utf-8"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testEmptyBodyIsRejected() async {
        let transport = StubImageTransport([.init(body: "")])
        let downloader = makeDownloader(transport: transport)

        do {
            _ = try await downloader.data(for: avatarURL)
            XCTFail("Expected ImageDownloadError.emptyResponse")
        } catch let error as ImageDownloadError {
            XCTAssertEqual(error, .emptyResponse)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPrefetchWarmsCacheAndIgnoresFailures() async throws {
        let missingURL = URL(string: "https://cdn.example.com/missing.png")!
        let transport = StubImageTransport([
            .init(statusCode: 404, body: "missing", contentType: "text/plain"),
            .init(),
        ])
        let downloader = makeDownloader(transport: transport)

        // Order inside the task group is not guaranteed, so prefetch
        // one URL that fails and then the one that succeeds.
        await downloader.prefetch([missingURL])
        await downloader.prefetch([avatarURL, avatarURL])

        let cached = await downloader.cachedData(for: avatarURL)
        XCTAssertEqual(cached, Data("png-bytes".utf8))
        let missing = await downloader.cachedData(for: missingURL)
        XCTAssertNil(missing)
        let count = await transport.requests.count
        XCTAssertEqual(count, 2, "Duplicate prefetch URLs download once")
    }

    func testEvictionForcesRedownload() async throws {
        let transport = StubImageTransport([.init()])
        let downloader = makeDownloader(transport: transport)

        let before = await downloader.cachedData(for: avatarURL)
        XCTAssertNil(before)

        _ = try await downloader.data(for: avatarURL)
        await downloader.removeCachedData(for: avatarURL)
        _ = try await downloader.data(for: avatarURL)
        await downloader.removeAllCachedData()
        let after = await downloader.cachedData(for: avatarURL)
        XCTAssertNil(after)

        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testRetryableClassification() {
        XCTAssertTrue(ImageDownloadError.http(statusCode: 429).isRetryable)
        XCTAssertTrue(ImageDownloadError.http(statusCode: 500).isRetryable)
        XCTAssertFalse(ImageDownloadError.http(statusCode: 404).isRetryable)
        XCTAssertTrue(ImageDownloadError.transport("offline").isRetryable)
        XCTAssertFalse(ImageDownloadError.invalidContentType("text/html").isRetryable)
        XCTAssertFalse(ImageDownloadError.emptyResponse.isRetryable)
    }
}
