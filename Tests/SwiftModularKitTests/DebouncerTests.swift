import XCTest
@testable import SwiftModularKit

final class DebouncerTests: XCTestCase {
    func testOnlyLatestActionRuns() async throws {
        let debouncer = Debouncer(interval: .milliseconds(60))
        let recorder = Recorder()

        await debouncer.schedule { await recorder.append(1) }
        await debouncer.schedule { await recorder.append(2) }
        await debouncer.schedule { await recorder.append(3) }

        try await Task.sleep(for: .milliseconds(180))
        let values = await recorder.values
        XCTAssertEqual(values, [3])
    }

    func testCancelDropsPendingAction() async throws {
        let debouncer = Debouncer(interval: .milliseconds(60))
        let recorder = Recorder()

        await debouncer.schedule { await recorder.append(1) }
        await debouncer.cancel()

        try await Task.sleep(for: .milliseconds(150))
        let values = await recorder.values
        XCTAssertTrue(values.isEmpty)
        let pending = await debouncer.isPending
        XCTAssertFalse(pending)
    }

    func testFlushRunsPendingActionImmediately() async {
        let debouncer = Debouncer(interval: .seconds(10))
        let recorder = Recorder()

        await debouncer.schedule { await recorder.append(7) }
        await debouncer.flush()

        let values = await recorder.values
        XCTAssertEqual(values, [7])
    }
}

final class ThrottlerTests: XCTestCase {
    func testLeadingCallRunsImmediatelyAndTrailingCoalesces() async throws {
        let throttler = Throttler(interval: .milliseconds(120))
        let recorder = Recorder()

        await throttler.schedule { await recorder.append(1) }
        await throttler.schedule { await recorder.append(2) }
        await throttler.schedule { await recorder.append(3) }

        var values = await recorder.values
        XCTAssertEqual(values, [1])

        try await Task.sleep(for: .milliseconds(260))
        values = await recorder.values
        XCTAssertEqual(values, [1, 3])
    }

    func testTrailingDisabledDropsCallsInsideInterval() async throws {
        let throttler = Throttler(interval: .milliseconds(120), trailing: false)
        let recorder = Recorder()

        await throttler.schedule { await recorder.append(1) }
        await throttler.schedule { await recorder.append(2) }

        try await Task.sleep(for: .milliseconds(220))
        let values = await recorder.values
        XCTAssertEqual(values, [1])
    }

    func testCancelDropsTrailingAction() async throws {
        let throttler = Throttler(interval: .milliseconds(120))
        let recorder = Recorder()

        await throttler.schedule { await recorder.append(1) }
        await throttler.schedule { await recorder.append(2) }
        await throttler.cancel()

        try await Task.sleep(for: .milliseconds(220))
        let values = await recorder.values
        XCTAssertEqual(values, [1])
    }
}

private actor Recorder {
    private(set) var values: [Int] = []
    func append(_ value: Int) { values.append(value) }
}
