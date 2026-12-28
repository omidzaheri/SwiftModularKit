import XCTest
@testable import SwiftModularKit

final class AgentMemoryTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private let day: TimeInterval = 24 * 3600

    func testRememberAndRecallByTokenOverlap() {
        var memory = AgentMemory()
        memory.remember("User prefers SwiftUI over UIKit",
                        id: "a", tags: ["Swift"], importance: 0.8, at: at(0))
        memory.remember("User drinks tea in the morning",
                        id: "b", importance: 0.3, at: at(0))

        let results = memory.recall("which UI framework, SwiftUI?", at: at(60))
        XCTAssertEqual(results.map(\.entry.id), ["a"])
        XCTAssertTrue(results[0].matchedTokens.contains("swiftui"))
        XCTAssertEqual(results[0].entry.accessCount, 1)
        XCTAssertEqual(results[0].entry.lastAccessedAt, at(60))
    }

    func testDuplicateFactMergesInsteadOfDuplicating() {
        var memory = AgentMemory()
        memory.remember("Ships on Fridays.", id: "a",
                        tags: ["release"], importance: 0.4, at: at(0))
        let again = memory.remember("ships   on fridays", id: "b",
                                    tags: ["habit"], importance: 0.9, at: at(day))

        XCTAssertTrue(again.wasDuplicate)
        XCTAssertEqual(memory.count, 1)
        XCTAssertEqual(again.entry.id, "a")
        XCTAssertEqual(again.entry.tags, ["release", "habit"])
        XCTAssertEqual(again.entry.importance, 0.9, accuracy: 0.0001)
    }

    func testEmptyTextStoresNothing() {
        var memory = AgentMemory()
        memory.remember("   ", at: at(0))
        XCTAssertEqual(memory.count, 0)
    }

    func testExpiredMemoriesNeverRecallAndPruneCounts() {
        var memory = AgentMemory()
        memory.remember("One-time code is 1234", id: "code",
                        ttl: 300, at: at(0))
        memory.remember("Lives in Tehran", id: "home", at: at(0))

        XCTAssertEqual(memory.recall("code", at: at(299)).map(\.entry.id), ["code"])
        XCTAssertTrue(memory.recall("code", at: at(300)).isEmpty)
        XCTAssertEqual(memory.count, 1) // pruned by recall
        XCTAssertEqual(memory.pruneExpired(at: at(10 * day)), 0)
    }

    func testImportanceCanOutrankFreshTrivia() {
        var memory = AgentMemory(halfLife: day)
        memory.remember("Allergic to penicillin", id: "old-important",
                        importance: 1.0, at: at(0))
        memory.remember("Mentioned penicillin once in passing", id: "fresh-trivial",
                        importance: 0.0, at: at(2 * day))

        // Two half-lives old but importance 1.0 beats fresh importance 0.
        let results = memory.recall("penicillin", at: at(2 * day))
        XCTAssertEqual(results.first?.entry.id, "old-important")
    }

    func testTagFilterAndTagMatchBoost() {
        var memory = AgentMemory()
        memory.remember("Deploy window is Thursday", id: "work",
                        tags: ["work"], at: at(0))
        memory.remember("Deploy the garden hose", id: "home",
                        tags: ["home"], at: at(0))

        let filtered = memory.recall("deploy", tags: ["WORK"], at: at(60))
        XCTAssertEqual(filtered.map(\.entry.id), ["work"])

        // Query naming a tag recalls through the tag alone.
        let byTag = memory.recall("work", at: at(120))
        XCTAssertEqual(byTag.map(\.entry.id), ["work"])
        XCTAssertEqual(byTag[0].matchedTokens, ["work"])
    }

    func testCapacityEvictsLowestRetentionNotTheNewEntry() {
        var memory = AgentMemory(capacity: 2, halfLife: day)
        memory.remember("Old trivia", id: "trivia", importance: 0.0, at: at(0))
        memory.remember("Critical fact", id: "critical", importance: 1.0, at: at(0))
        let result = memory.remember("Brand new note", id: "new",
                                     importance: 0.0, at: at(3 * day))

        XCTAssertEqual(result.evictedIDs, ["trivia"])
        XCTAssertEqual(Set(memory.entries.map(\.id)), ["critical", "new"])
    }

    func testForgetByIDAndTag() {
        var memory = AgentMemory()
        memory.remember("Blood type O+", id: "h1", tags: ["health"], at: at(0))
        memory.remember("Takes vitamin D", id: "h2", tags: ["Health"], at: at(0))
        memory.remember("Likes Swift", id: "s1", tags: ["swift"], at: at(0))

        XCTAssertEqual(memory.forget(tag: "HEALTH"), 2)
        XCTAssertTrue(memory.forget(id: "s1"))
        XCTAssertFalse(memory.forget(id: "s1"))
        XCTAssertEqual(memory.count, 0)
    }

    func testContextBlockCapsCharactersWithWholeBullets() {
        var memory = AgentMemory()
        memory.remember("Prefers dark mode everywhere", id: "a",
                        importance: 0.9, at: at(0))
        memory.remember("Prefers " + String(repeating: "very ", count: 40) + "long answers",
                        id: "b", importance: 0.8, at: at(0))

        let block = memory.contextBlock(for: "prefers", maxCharacters: 80, at: at(60))
        XCTAssertLessThanOrEqual(block.count, 80)
        XCTAssertTrue(block.contains("- Prefers dark mode everywhere"))
        XCTAssertFalse(block.contains("long answers"))
        XCTAssertEqual(memory.contextBlock(for: "unrelated-xyz", at: at(60)), "")
    }

    func testCodableRoundTripPreservesEntries() throws {
        var memory = AgentMemory(capacity: 10, halfLife: day)
        memory.remember("Ships iOS apps", id: "a", tags: ["swift"],
                        importance: 0.7, ttl: day, at: at(0))
        _ = memory.recall("ios", at: at(60))

        let data = try JSONEncoder().encode(memory)
        let restored = try JSONDecoder().decode(AgentMemory.self, from: data)
        XCTAssertEqual(restored, memory)
        XCTAssertEqual(restored.entries[0].accessCount, 1)
    }
}
