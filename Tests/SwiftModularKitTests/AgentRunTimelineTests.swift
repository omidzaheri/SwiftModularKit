import XCTest
@testable import SwiftModularKit

final class AgentRunTimelineTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    func testHappyPathThinkingToolCallMessage() {
        var timeline = AgentRunTimeline()
        timeline.apply(.thinkingStarted(id: "think", title: "Planning"), at: at(0))
        timeline.apply(.stepSucceeded(id: "think"), at: at(2))
        timeline.apply(.toolCallStarted(id: "call_1", name: "get_weather", title: "Checking weather"), at: at(2))
        XCTAssertEqual(timeline.activeStep?.id, "call_1")
        XCTAssertEqual(timeline.progress, 0.5, accuracy: 0.001)
        timeline.apply(.stepSucceeded(id: "call_1"), at: at(5))
        timeline.apply(.messageAppended(id: "msg", title: "Sunny in Tehran"), at: at(5))
        timeline.apply(.runFinished, at: at(6))

        XCTAssertTrue(timeline.isFinished)
        XCTAssertEqual(timeline.progress, 1, accuracy: 0.001)
        XCTAssertEqual(timeline.totalDuration, 6)
        XCTAssertEqual(timeline.step(id: "call_1")?.duration, 3)
        XCTAssertEqual(timeline.slowestStep?.id, "call_1")
        XCTAssertNil(timeline.activeStep)
    }

    func testApprovalBlocksUntilResolved() {
        var timeline = AgentRunTimeline()
        timeline.apply(.approvalRequested(id: "appr", title: "Send the email?"), at: at(0))
        XCTAssertTrue(timeline.needsAttention)
        XCTAssertEqual(timeline.stepsNeedingAttention.map(\.id), ["appr"])

        timeline.apply(.approvalResolved(id: "appr", approved: true), at: at(30))
        XCTAssertFalse(timeline.needsAttention)
        XCTAssertEqual(timeline.step(id: "appr")?.state, .succeeded)
        XCTAssertEqual(timeline.step(id: "appr")?.duration, 30)
    }

    func testRejectedApprovalCancelsStepNotRun() {
        var timeline = AgentRunTimeline()
        timeline.apply(.approvalRequested(id: "appr", title: "Delete file?"), at: at(0))
        timeline.apply(.approvalResolved(id: "appr", approved: false), at: at(1))
        XCTAssertEqual(timeline.step(id: "appr")?.state, .cancelled)
        XCTAssertFalse(timeline.isFinished)
    }

    func testDuplicateStartAndUnknownIdsAreIgnored() {
        var timeline = AgentRunTimeline()
        timeline.apply(.toolCallStarted(id: "c", name: "search", title: "Searching"), at: at(0))
        // Stream reconnect replays the same start event.
        timeline.apply(.toolCallStarted(id: "c", name: "search", title: "Searching"), at: at(1))
        timeline.apply(.stepSucceeded(id: "missing"), at: at(1))
        XCTAssertEqual(timeline.steps.count, 1)
        XCTAssertEqual(timeline.step(id: "c")?.state, .running)
    }

    func testTerminalStepsAreImmutable() {
        var timeline = AgentRunTimeline()
        timeline.apply(.toolCallStarted(id: "c", name: "search", title: "Searching"), at: at(0))
        timeline.apply(.stepFailed(id: "c", reason: "timeout"), at: at(4))
        timeline.apply(.stepSucceeded(id: "c"), at: at(5)) // late duplicate
        XCTAssertEqual(timeline.step(id: "c")?.state, .failed(reason: "timeout"))
        XCTAssertEqual(timeline.step(id: "c")?.duration, 4)
    }

    func testRunFailureSettlesInFlightSteps() {
        var timeline = AgentRunTimeline()
        timeline.apply(.thinkingStarted(id: "t", title: "Planning"), at: at(0))
        timeline.apply(.stepSucceeded(id: "t"), at: at(1))
        timeline.apply(.toolCallStarted(id: "c", name: "pay", title: "Paying"), at: at(1))
        timeline.apply(.runFailed(reason: "network lost"), at: at(3))

        XCTAssertTrue(timeline.isFinished)
        XCTAssertEqual(timeline.failureReason, "network lost")
        XCTAssertEqual(timeline.step(id: "t")?.state, .succeeded)
        XCTAssertEqual(timeline.step(id: "c")?.state, .failed(reason: "network lost"))
        XCTAssertEqual(timeline.progress, 1, accuracy: 0.001)
    }

    func testCancelSettlesApprovalAndRunningSteps() {
        var timeline = AgentRunTimeline()
        timeline.apply(.toolCallStarted(id: "c", name: "search", title: "Searching"), at: at(0))
        timeline.apply(.approvalRequested(id: "a", title: "Continue?"), at: at(1))
        timeline.apply(.runCancelled, at: at(2))
        XCTAssertEqual(timeline.step(id: "c")?.state, .cancelled)
        XCTAssertEqual(timeline.step(id: "a")?.state, .cancelled)
        XCTAssertFalse(timeline.needsAttention)
    }

    func testEventsAfterFinishAreIgnored() {
        var timeline = AgentRunTimeline()
        timeline.apply(.messageAppended(id: "m", title: "Done"), at: at(0))
        timeline.apply(.runFinished, at: at(1))
        timeline.apply(.toolCallStarted(id: "late", name: "search", title: "Late"), at: at(2))
        XCTAssertEqual(timeline.steps.map(\.id), ["m"])
        XCTAssertEqual(timeline.totalDuration, 1)
    }

    func testEmptyTimelineReportsZeroProgress() {
        let timeline = AgentRunTimeline()
        XCTAssertEqual(timeline.progress, 0)
        XCTAssertNil(timeline.activeStep)
        XCTAssertNil(timeline.totalDuration)
        XCTAssertNil(timeline.slowestStep)
    }

    func testTimelineRoundTripsThroughCodable() throws {
        var timeline = AgentRunTimeline()
        timeline.apply(.toolCallStarted(id: "c", name: "search", title: "Searching"), at: at(0))
        timeline.apply(.stepFailed(id: "c", reason: "429"), at: at(2))
        timeline.apply(.runFinished, at: at(2))

        let data = try JSONEncoder().encode(timeline)
        let restored = try JSONDecoder().decode(AgentRunTimeline.self, from: data)
        XCTAssertEqual(restored, timeline)
    }
}
