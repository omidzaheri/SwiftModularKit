import XCTest
@testable import SwiftModularKit

final class SSEReconnectTests: XCTestCase {

    private func planner(
        maxAttempts: Int = 8,
        jitter: Double = 0
    ) -> SSEReconnectPlanner {
        SSEReconnectPlanner(
            maxAttempts: maxAttempts,
            baseDelay: .seconds(1),
            maxDelay: .seconds(30),
            multiplier: 2,
            jitter: jitter
        )
    }

    func testRetryableReasons() {
        XCTAssertTrue(SSEDisconnectReason.streamEnded.isRetryable)
        XCTAssertTrue(SSEDisconnectReason.networkError.isRetryable)
        for status in [408, 425, 429, 500, 502, 503, 599] {
            XCTAssertTrue(SSEDisconnectReason.httpStatus(status).isRetryable, "\(status)")
        }
    }

    func testFatalReasons() {
        XCTAssertFalse(SSEDisconnectReason.cancelled.isRetryable)
        // 204 is the spec's "stop reconnecting" signal.
        for status in [200, 204, 301, 400, 401, 403, 404, 410, 422] {
            XCTAssertFalse(SSEDisconnectReason.httpStatus(status).isRetryable, "\(status)")
        }
    }

    func testExponentialBackoffCappedAtMaxDelay() {
        let p = planner()
        XCTAssertEqual(p.delay(forAttempt: 1), .seconds(1))
        XCTAssertEqual(p.delay(forAttempt: 2), .seconds(2))
        XCTAssertEqual(p.delay(forAttempt: 3), .seconds(4))
        XCTAssertEqual(p.delay(forAttempt: 5), .seconds(16))
        XCTAssertEqual(p.delay(forAttempt: 6), .seconds(30)) // capped, not 32
        XCTAssertEqual(p.delay(forAttempt: 20), .seconds(30))
        XCTAssertEqual(p.delay(forAttempt: 0), .zero)
    }

    func testServerRetryHintReplacesBackoffAndIsClamped() {
        var p = planner()
        p.observe(ServerSentEvent(data: "x", retryMilliseconds: 2500))
        XCTAssertEqual(p.delay(forAttempt: 1), .milliseconds(2500))
        XCTAssertEqual(p.delay(forAttempt: 4), .milliseconds(2500))

        p.observe(ServerSentEvent(data: "x", retryMilliseconds: 3_600_000))
        XCTAssertEqual(p.delay(forAttempt: 1), .seconds(30)) // clamped to maxDelay
    }

    func testJitterSpreadIsDeterministicWithPinnedUnit() {
        let p = planner(jitter: 0.2)
        XCTAssertEqual(p.delay(forAttempt: 2, randomUnit: 0), .milliseconds(1600))
        XCTAssertEqual(p.delay(forAttempt: 2, randomUnit: 0.5), .seconds(2))
        XCTAssertEqual(p.delay(forAttempt: 2, randomUnit: 1), .milliseconds(2400))
        // Out-of-range units are clamped, not trusted.
        XCTAssertEqual(p.delay(forAttempt: 2, randomUnit: 99), .milliseconds(2400))
    }

    func testHeadersCarryLastEventIDAfterObserve() {
        var p = planner()
        XCTAssertNil(p.requestHeaders["Last-Event-ID"])
        XCTAssertEqual(p.requestHeaders["Accept"], "text/event-stream")

        p.observe(ServerSentEvent(id: "42", data: "token"))
        XCTAssertEqual(p.requestHeaders["Last-Event-ID"], "42")

        // Events without an id keep the previous resume point.
        p.observe(ServerSentEvent(data: "token"))
        XCTAssertEqual(p.requestHeaders["Last-Event-ID"], "42")

        p.observe(ServerSentEvent(id: "43", data: "token"))
        XCTAssertEqual(p.requestHeaders["Last-Event-ID"], "43")
    }

    func testPlanReconnectReturnsDelayAndResumeHeaders() {
        var p = planner()
        p.observe(ServerSentEvent(id: "7", data: "token"))
        let decision = p.planReconnect(after: .networkError, randomUnit: 0.5)
        XCTAssertEqual(
            decision,
            .reconnect(after: .seconds(1), headers: [
                "Accept": "text/event-stream",
                "Cache-Control": "no-cache",
                "Last-Event-ID": "7",
            ])
        )
        XCTAssertEqual(p.attemptCount, 1)
    }

    func testGiveUpOnFatalReasonWithoutSpendingAttempt() {
        var p = planner()
        XCTAssertEqual(p.planReconnect(after: .httpStatus(401)), .giveUp)
        XCTAssertEqual(p.planReconnect(after: .cancelled), .giveUp)
        XCTAssertEqual(p.planReconnect(after: .httpStatus(204)), .giveUp)
        XCTAssertEqual(p.attemptCount, 0)
    }

    func testAttemptBudgetExhaustsThenResetsOnSuccess() {
        var p = planner(maxAttempts: 2)
        XCTAssertNotEqual(p.planReconnect(after: .streamEnded), .giveUp)
        XCTAssertNotEqual(p.planReconnect(after: .streamEnded), .giveUp)
        XCTAssertEqual(p.planReconnect(after: .streamEnded), .giveUp)

        p.connectionEstablished()
        XCTAssertEqual(p.attemptCount, 0)
        XCTAssertNotEqual(p.planReconnect(after: .streamEnded), .giveUp)
    }

    func testZeroMaxAttemptsNeverReconnects() {
        var p = planner(maxAttempts: 0)
        XCTAssertEqual(p.planReconnect(after: .networkError), .giveUp)
    }

    func testResumePointSurvivesSuccessfulReconnect() {
        var p = planner()
        p.observe(ServerSentEvent(id: "99", data: "token"))
        _ = p.planReconnect(after: .networkError)
        p.connectionEstablished()
        XCTAssertEqual(p.requestHeaders["Last-Event-ID"], "99")
    }

    func testParserAndPlannerCompose() {
        // End to end: parse a stream, feed events to the planner, drop,
        // and resume from the last id the parser carried forward.
        var parser = SSEParser()
        var p = planner()
        let events = parser.feed("id: 1\ndata: hel\n\nid: 2\nretry: 3000\ndata: lo\n\n")
        XCTAssertEqual(events.count, 2)
        events.forEach { p.observe($0) }

        let decision = p.planReconnect(after: .streamEnded, randomUnit: 0.5)
        guard case .reconnect(let delay, let headers) = decision else {
            return XCTFail("expected reconnect, got \(decision)")
        }
        XCTAssertEqual(delay, .seconds(3)) // server retry hint wins
        XCTAssertEqual(headers["Last-Event-ID"], "2")
    }
}
