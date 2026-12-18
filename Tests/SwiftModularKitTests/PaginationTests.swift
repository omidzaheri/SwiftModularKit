import XCTest
@testable import SwiftModularKit

private struct Item: Identifiable, Sendable, Equatable {
    let id: Int
}

private struct StubError: Error, Equatable {}

/// Replays queued outcomes in order and records every cursor it was
/// asked for. An optional delay keeps a fetch in flight so coalescing
/// and refresh-during-load can be observed.
private actor StubFetcher {
    struct Outcome: Sendable {
        var result: Result<Page<Item, Int>, StubError>
        var delayMilliseconds: Int = 0
    }

    private var outcomes: [Outcome]
    private(set) var cursors: [Int?] = []

    init(_ outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func fetch(_ cursor: Int?) async throws -> Page<Item, Int> {
        cursors.append(cursor)
        let outcome = outcomes.removeFirst()
        if outcome.delayMilliseconds > 0 {
            try await Task.sleep(for: .milliseconds(outcome.delayMilliseconds))
        }
        return try outcome.result.get()
    }
}

private func page(_ ids: [Int], next: Int?) -> StubFetcher.Outcome {
    .init(result: .success(Page(items: ids.map(Item.init), nextCursor: next)))
}

final class PaginationTests: XCTestCase {
    private func makePaginator(
        _ outcomes: [StubFetcher.Outcome]
    ) -> (Paginator<Item, Int>, StubFetcher) {
        let stub = StubFetcher(outcomes)
        let paginator = Paginator<Item, Int> { cursor in
            try await stub.fetch(cursor)
        }
        return (paginator, stub)
    }

    func testLoadNextAppendsPagesUntilCursorRunsOut() async throws {
        let (paginator, stub) = makePaginator([
            page([1, 2], next: 1),
            page([3, 4], next: 2),
            page([5], next: nil),
        ])

        let first = try await paginator.loadNext()
        XCTAssertEqual(first.map(\.id), [1, 2])
        var hasMore = await paginator.hasMore
        XCTAssertTrue(hasMore)

        try await paginator.loadNext()
        let last = try await paginator.loadNext()
        XCTAssertEqual(last.map(\.id), [5])
        hasMore = await paginator.hasMore
        XCTAssertFalse(hasMore)

        let items = await paginator.items
        XCTAssertEqual(items.map(\.id), [1, 2, 3, 4, 5])
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil, 1, 2])
    }

    func testLoadNextAfterEndDoesNotFetch() async throws {
        let (paginator, stub) = makePaginator([page([1], next: nil)])

        try await paginator.loadNext()
        let extra = try await paginator.loadNext()

        XCTAssertEqual(extra, [])
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil])
    }

    func testOverlappingPagesAreDeduplicatedByID() async throws {
        let (paginator, _) = makePaginator([
            page([1, 2, 3], next: 1),
            // New content shifted the window: 3 repeats, 4 is new.
            page([3, 4, 4], next: nil),
        ])

        try await paginator.loadNext()
        let appended = try await paginator.loadNext()

        XCTAssertEqual(appended.map(\.id), [4])
        let items = await paginator.items
        XCTAssertEqual(items.map(\.id), [1, 2, 3, 4])
    }

    func testFailureKeepsItemsAndCursorForRetry() async throws {
        let (paginator, stub) = makePaginator([
            page([1, 2], next: 1),
            .init(result: .failure(StubError())),
            page([3], next: nil),
        ])

        try await paginator.loadNext()
        do {
            try await paginator.loadNext()
            XCTFail("expected the stubbed failure")
        } catch is StubError {}

        var items = await paginator.items
        XCTAssertEqual(items.map(\.id), [1, 2])
        let hasMore = await paginator.hasMore
        XCTAssertTrue(hasMore)

        // The retry asks for the same page again, not the one after.
        let appended = try await paginator.loadNext()
        XCTAssertEqual(appended.map(\.id), [3])
        items = await paginator.items
        XCTAssertEqual(items.map(\.id), [1, 2, 3])
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil, 1, 1])
    }

    func testConcurrentLoadNextCoalescesIntoOneFetch() async throws {
        var slow = page([1, 2], next: nil)
        slow.delayMilliseconds = 150
        let (paginator, stub) = makePaginator([slow])

        async let first = paginator.loadNext()
        async let second = paginator.loadNext()
        let (a, b) = try await (first, second)

        XCTAssertEqual(a.map(\.id), [1, 2])
        XCTAssertEqual(b.map(\.id), [1, 2])
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil])
        let items = await paginator.items
        XCTAssertEqual(items.map(\.id), [1, 2])
    }

    func testRefreshReplacesItemsAndRestartsCursor() async throws {
        let (paginator, stub) = makePaginator([
            page([1, 2], next: 1),
            page([3], next: nil),
            page([9, 8], next: 1),
        ])

        try await paginator.loadNext()
        try await paginator.loadNext()
        let refreshed = try await paginator.refresh()

        XCTAssertEqual(refreshed.map(\.id), [9, 8])
        let items = await paginator.items
        XCTAssertEqual(items.map(\.id), [9, 8])
        let hasMore = await paginator.hasMore
        XCTAssertTrue(hasMore)
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil, 1, nil])
    }

    func testRefreshDuringLoadDiscardsStalePage() async throws {
        var slow = page([1, 2], next: 1)
        slow.delayMilliseconds = 200
        let (paginator, _) = makePaginator([
            slow,
            page([7], next: nil),
        ])

        let staleLoad = Task { try await paginator.loadNext() }
        // Let the first fetch get in flight, then refresh under it.
        try await Task.sleep(for: .milliseconds(50))
        let refreshed = try await paginator.refresh()
        XCTAssertEqual(refreshed.map(\.id), [7])

        // The stale page lands afterwards and must not append.
        _ = try await staleLoad.value
        let items = await paginator.items
        XCTAssertEqual(items.map(\.id), [7])
        let hasMore = await paginator.hasMore
        XCTAssertFalse(hasMore)
    }

    func testSameCursorEndsPaginationInsteadOfLooping() async throws {
        let (paginator, stub) = makePaginator([
            page([1], next: 1),
            // Backend echoes the cursor it was given: no progress.
            page([2], next: 1),
        ])

        try await paginator.loadNext()
        try await paginator.loadNext()

        let hasMore = await paginator.hasMore
        XCTAssertFalse(hasMore)
        let extra = try await paginator.loadNext()
        XCTAssertEqual(extra, [])
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil, 1])
    }

    func testEmptyFirstPageWithNoCursorEndsPagination() async throws {
        let (paginator, _) = makePaginator([page([], next: nil)])

        let appended = try await paginator.loadNext()

        XCTAssertEqual(appended, [])
        let hasMore = await paginator.hasMore
        XCTAssertFalse(hasMore)
    }

    func testLoadAllDrainsPagesAndRespectsCap() async throws {
        let (paginator, stub) = makePaginator([
            page([1], next: 1),
            page([2], next: 2),
            page([3], next: 3),
            page([4], next: nil),
        ])

        let appended = try await paginator.loadAll(maxPages: 2)
        XCTAssertEqual(appended.map(\.id), [1, 2])
        var hasMore = await paginator.hasMore
        XCTAssertTrue(hasMore)

        let rest = try await paginator.loadAll()
        XCTAssertEqual(rest.map(\.id), [3, 4])
        hasMore = await paginator.hasMore
        XCTAssertFalse(hasMore)
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil, 1, 2, 3])
    }

    func testShouldLoadMoreNearEndOnly() async throws {
        var slow = page([11, 12], next: nil)
        slow.delayMilliseconds = 150
        let (paginator, _) = makePaginator([
            page(Array(1...10), next: 1),
            slow,
        ])

        // Nothing loaded yet: the first page should be requested.
        var should = await paginator.shouldLoadMore(nearEnd: 0)
        XCTAssertTrue(should)

        try await paginator.loadNext()
        should = await paginator.shouldLoadMore(nearEnd: 2, threshold: 5)
        XCTAssertFalse(should)
        should = await paginator.shouldLoadMore(nearEnd: 6, threshold: 5)
        XCTAssertTrue(should)

        // While a fetch is in flight, don't ask again.
        let loading = Task { try await paginator.loadNext() }
        try await Task.sleep(for: .milliseconds(50))
        should = await paginator.shouldLoadMore(nearEnd: 9, threshold: 5)
        XCTAssertFalse(should)
        _ = try await loading.value

        // Pagination ended: never ask again.
        should = await paginator.shouldLoadMore(nearEnd: 11, threshold: 5)
        XCTAssertFalse(should)
    }

    func testResetClearsStateWithoutFetching() async throws {
        let (paginator, stub) = makePaginator([
            page([1, 2], next: 1),
            page([5], next: nil),
        ])

        try await paginator.loadNext()
        await paginator.reset()

        let items = await paginator.items
        XCTAssertEqual(items, [])
        let hasMore = await paginator.hasMore
        XCTAssertTrue(hasMore)

        let appended = try await paginator.loadNext()
        XCTAssertEqual(appended.map(\.id), [5])
        let cursors = await stub.cursors
        XCTAssertEqual(cursors, [nil, nil])
    }
}
