import XCTest
@testable import SwiftModularKit

private enum StubError: Error, Equatable {
    case transient
    case permanent
}

/// Counts attempts across the @Sendable operation closure.
private actor AttemptCounter {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

final class RetryTests: XCTestCase {
    private func fastPolicy(maxAttempts: Int = 3) -> RetryPolicy {
        RetryPolicy(
            maxAttempts: maxAttempts,
            initialDelay: .milliseconds(1),
            maxDelay: .milliseconds(5),
            multiplier: 2,
            jitter: 0
        )
    }

    func testSucceedsAfterTransientFailures() async throws {
        let counter = AttemptCounter()
        let value = try await Retry.run(policy: fastPolicy()) {
            let attempt = await counter.next()
            if attempt < 3 { throw StubError.transient }
            return "ok"
        }
        XCTAssertEqual(value, "ok")
        let attempts = await counter.count
        XCTAssertEqual(attempts, 3)
    }

    func testRethrowsLastErrorWhenAttemptsRunOut() async {
        let counter = AttemptCounter()
        do {
            _ = try await Retry.run(policy: fastPolicy(maxAttempts: 2)) {
                _ = await counter.next()
                throw StubError.transient
            }
            XCTFail("Expected the last error to be rethrown")
        } catch let error as StubError {
            XCTAssertEqual(error, .transient)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let attempts = await counter.count
        XCTAssertEqual(attempts, 2)
    }

    func testShouldRetryCanStopRetrying() async {
        let counter = AttemptCounter()
        do {
            _ = try await Retry.run(
                policy: fastPolicy(maxAttempts: 5),
                shouldRetry: { ($0 as? StubError) == .transient }
            ) {
                _ = await counter.next()
                throw StubError.permanent
            }
            XCTFail("Expected the permanent error to be rethrown")
        } catch let error as StubError {
            XCTAssertEqual(error, .permanent)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let attempts = await counter.count
        XCTAssertEqual(attempts, 1)
    }

    func testCancellationIsNeverRetried() async {
        let counter = AttemptCounter()
        do {
            _ = try await Retry.run(policy: fastPolicy(maxAttempts: 5)) {
                _ = await counter.next()
                throw CancellationError()
            }
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let attempts = await counter.count
        XCTAssertEqual(attempts, 1)
    }

    func testOnRetryReportsUpcomingAttempt() async throws {
        let counter = AttemptCounter()
        let reported = AttemptCounter()
        _ = try await Retry.run(
            policy: fastPolicy(),
            onRetry: { _, _ in Task { _ = await reported.next() } }
        ) {
            let attempt = await counter.next()
            if attempt < 3 { throw StubError.transient }
            return attempt
        }
        // onRetry fires synchronously before each wait; give the
        // unstructured tasks a moment to record.
        try await Task.sleep(for: .milliseconds(50))
        let retries = await reported.count
        XCTAssertEqual(retries, 2)
    }

    func testBaseDelayGrowsExponentiallyAndCaps() {
        let policy = RetryPolicy(
            maxAttempts: 6,
            initialDelay: .milliseconds(100),
            maxDelay: .milliseconds(500),
            multiplier: 2,
            jitter: 0
        )
        XCTAssertEqual(policy.baseDelay(forRetry: 1), .milliseconds(100))
        XCTAssertEqual(policy.baseDelay(forRetry: 2), .milliseconds(200))
        XCTAssertEqual(policy.baseDelay(forRetry: 3), .milliseconds(400))
        XCTAssertEqual(policy.baseDelay(forRetry: 4), .milliseconds(500))
        XCTAssertEqual(policy.baseDelay(forRetry: 5), .milliseconds(500))
    }

    func testJitterStaysWithinSpreadAndCap() {
        let policy = RetryPolicy(
            maxAttempts: 4,
            initialDelay: .milliseconds(100),
            maxDelay: .milliseconds(110),
            multiplier: 1,
            jitter: 0.5
        )
        for _ in 0..<100 {
            let delay = policy.delay(forRetry: 1)
            XCTAssertGreaterThanOrEqual(delay, .milliseconds(50))
            XCTAssertLessThanOrEqual(delay, .milliseconds(110))
        }
    }

    func testPolicyClampsInvalidValues() {
        let policy = RetryPolicy(maxAttempts: 0, multiplier: 0.5, jitter: 2)
        XCTAssertEqual(policy.maxAttempts, 1)
        XCTAssertEqual(policy.multiplier, 1)
        XCTAssertEqual(policy.jitter, 1)
    }
}
