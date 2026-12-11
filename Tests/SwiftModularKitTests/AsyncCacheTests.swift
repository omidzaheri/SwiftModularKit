import XCTest
@testable import SwiftModularKit

final class AsyncCacheTests: XCTestCase {
    func testSetAndGet() async {
        let cache = AsyncCache<String, Int>()
        await cache.set(42, forKey: "answer")
        let value = await cache.value(forKey: "answer")
        XCTAssertEqual(value, 42)
    }

    func testMissingKeyReturnsNil() async {
        let cache = AsyncCache<String, Int>()
        let value = await cache.value(forKey: "nope")
        XCTAssertNil(value)
    }

    func testExpiredEntryIsEvicted() async {
        let clock = TestClock()
        let cache = AsyncCache<String, Int>(defaultTTL: 10, now: { clock.now })
        await cache.set(1, forKey: "k")
        clock.advance(by: 11)
        let value = await cache.value(forKey: "k")
        XCTAssertNil(value)
        let count = await cache.count
        XCTAssertEqual(count, 0)
    }

    func testCacheAsideLoadsOnce() async {
        let cache = AsyncCache<String, Int>()
        let counter = Counter()
        let first = await cache.value(forKey: "k") { await counter.next() }
        let second = await cache.value(forKey: "k") { await counter.next() }
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 1)
    }
}

private final class TestClock: @unchecked Sendable {
    private(set) var now = Date(timeIntervalSince1970: 0)
    func advance(by seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

private actor Counter {
    private var value = 0
    func next() -> Int {
        value += 1
        return value
    }
}
