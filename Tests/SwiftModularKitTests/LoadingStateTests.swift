import XCTest
@testable import SwiftModularKit

private enum TestError: Error, Equatable {
    case offline
}

final class LoadingStateTests: XCTestCase {
    private typealias State = LoadingState<[Int], TestError>

    func testIdleHasNoValueOrError() {
        let state = State.idle
        XCTAssertTrue(state.isIdle)
        XCTAssertFalse(state.isLoading)
        XCTAssertFalse(state.hasValue)
        XCTAssertNil(state.value)
        XCTAssertNil(state.error)
    }

    func testLoadingWithoutPreviousHasNoValue() {
        let state = State.loading(previous: nil)
        XCTAssertTrue(state.isLoading)
        XCTAssertFalse(state.hasValue)
        XCTAssertNil(state.value)
    }

    func testLoadingWithPreviousKeepsStaleValueVisible() {
        let state = State.loading(previous: [1, 2, 3])
        XCTAssertTrue(state.isLoading)
        XCTAssertTrue(state.hasValue)
        XCTAssertEqual(state.value, [1, 2, 3])
    }

    func testLoadedExposesValue() {
        let state = State.loaded([42])
        XCTAssertTrue(state.isLoaded)
        XCTAssertEqual(state.value, [42])
        XCTAssertNil(state.error)
    }

    func testFailedExposesErrorAndNoValue() {
        let state = State.failed(.offline)
        XCTAssertTrue(state.isFailed)
        XCTAssertEqual(state.error, .offline)
        XCTAssertNil(state.value)
    }

    func testLoadingKeepingPreviousFromLoaded() {
        XCTAssertEqual(
            State.loaded([1, 2]).loadingKeepingPrevious(),
            .loading(previous: [1, 2])
        )
    }

    func testLoadingKeepingPreviousFromIdleAndFailed() {
        XCTAssertEqual(State.idle.loadingKeepingPrevious(), .loading(previous: nil))
        XCTAssertEqual(
            State.failed(.offline).loadingKeepingPrevious(),
            .loading(previous: nil)
        )
    }

    func testMapTransformsLoadedAndPreviousValues() {
        XCTAssertEqual(
            State.loaded([1, 2]).map { $0.count },
            .loaded(2)
        )
        XCTAssertEqual(
            State.loading(previous: [1, 2, 3]).map { $0.count },
            .loading(previous: 3)
        )
        XCTAssertEqual(
            State.loading(previous: nil).map { $0.count },
            .loading(previous: nil)
        )
    }

    func testMapLeavesIdleAndFailedUntouched() {
        XCTAssertEqual(State.idle.map { $0.count }, .idle)
        XCTAssertEqual(State.failed(.offline).map { $0.count }, .failed(.offline))
    }

    func testLoadSuccessBecomesLoaded() async {
        let state = await LoadingState<[Int], Error>.load { [7, 8] }
        XCTAssertEqual(state.value, [7, 8])
        XCTAssertTrue(state.isLoaded)
    }

    func testLoadFailureBecomesFailed() async {
        let state = await LoadingState<[Int], Error>.load {
            throw TestError.offline
        }
        XCTAssertTrue(state.isFailed)
        XCTAssertEqual(state.error as? TestError, .offline)
    }

    func testLoadCancellationRestoresPreviousValue() async {
        let state = await LoadingState<[Int], Error>.load(previous: [1]) {
            throw CancellationError()
        }
        XCTAssertEqual(state.value, [1])
        XCTAssertTrue(state.isLoaded)
    }

    func testLoadCancellationWithoutPreviousReturnsToIdle() async {
        let state = await LoadingState<[Int], Error>.load {
            throw CancellationError()
        }
        XCTAssertTrue(state.isIdle)
    }
}
