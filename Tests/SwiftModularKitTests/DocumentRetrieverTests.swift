import XCTest
@testable import SwiftModularKit

final class DocumentRetrieverTests: XCTestCase {

    // MARK: - TextChunker

    func testShortDocumentIsOneChunk() {
        let chunker = TextChunker(maxCharacters: 100, overlapCharacters: 20)
        let chunks = chunker.chunks(documentID: "a.md", text: "  hello world  ")
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks[0].id, "a.md#0")
        XCTAssertEqual(chunks[0].text, "hello world")
    }

    func testEmptyAndWhitespaceDocumentsProduceNoChunks() {
        let chunker = TextChunker()
        XCTAssertTrue(chunker.chunks(documentID: "a", text: "").isEmpty)
        XCTAssertTrue(chunker.chunks(documentID: "a", text: " \n\n ").isEmpty)
    }

    func testLongDocumentChunksRespectMaxAndOverlap() {
        let sentence = "Swift concurrency keeps the main actor free for UI work. "
        let text = String(repeating: sentence, count: 60)
        let chunker = TextChunker(maxCharacters: 400, overlapCharacters: 80)
        let chunks = chunker.chunks(documentID: "doc", text: text)
        XCTAssertGreaterThan(chunks.count, 3)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.text.count, 400)
            XCTAssertFalse(chunk.text.hasPrefix(" "))
        }
        // Offsets move forward and consecutive chunks share content.
        for (a, b) in zip(chunks, chunks.dropFirst()) {
            XCTAssertLessThan(a.startOffset, b.startOffset)
            XCTAssertLessThan(b.startOffset, a.startOffset + a.text.count)
        }
        XCTAssertEqual(chunks.map(\.index), Array(0..<chunks.count))
    }

    func testChunkerPrefersParagraphBoundaries() {
        let paraA = String(repeating: "alpha ", count: 40)   // 240 chars
        let paraB = String(repeating: "beta ", count: 40)
        let text = paraA + "\n\n" + paraB + "\n\n" + paraA
        let chunker = TextChunker(maxCharacters: 300, overlapCharacters: 0)
        let chunks = chunker.chunks(documentID: "d", text: text)
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertTrue(chunks[0].text.contains("alpha"))
        XCTAssertFalse(chunks[0].text.contains("beta"))
    }

    func testOverlapIsCappedBelowWindow() {
        let chunker = TextChunker(maxCharacters: 100, overlapCharacters: 500)
        XCTAssertLessThanOrEqual(chunker.overlapCharacters, 50)
    }

    // MARK: - VectorIndex

    private func chunk(_ doc: String, _ index: Int, _ text: String) -> TextChunk {
        TextChunk(documentID: doc, index: index, startOffset: 0, text: text)
    }

    func testSearchRanksByCosineAndFiltersWeakMatches() throws {
        var index = VectorIndex(dimension: 3)
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 0, "cats"),
                                       vector: [1, 0, 0]))
        try index.upsert(EmbeddedChunk(chunk: chunk("b", 0, "dogs"),
                                       vector: [0.7, 0.7, 0]))
        try index.upsert(EmbeddedChunk(chunk: chunk("c", 0, "rockets"),
                                       vector: [0, 0, 1]))
        let hits = try index.search(query: [1, 0, 0], topK: 5,
                                    minimumScore: 0.5)
        XCTAssertEqual(hits.map(\.chunk.id), ["a#0", "b#0"])
        XCTAssertEqual(hits[0].score, 1.0, accuracy: 1e-9)
    }

    func testSearchIsScaleInvariant() throws {
        var index = VectorIndex(dimension: 2)
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 0, "x"),
                                       vector: [30, 40]))
        let hits = try index.search(query: [3, 4])
        XCTAssertEqual(hits[0].score, 1.0, accuracy: 1e-9)
    }

    func testDimensionMismatchAndZeroVectorThrow() {
        var index = VectorIndex(dimension: 3)
        XCTAssertThrowsError(try index.upsert(
            EmbeddedChunk(chunk: chunk("a", 0, "x"), vector: [1, 2]))) {
            XCTAssertEqual($0 as? VectorIndexError,
                           .dimensionMismatch(expected: 3, got: 2))
        }
        XCTAssertThrowsError(try index.upsert(
            EmbeddedChunk(chunk: chunk("a", 0, "x"), vector: [0, 0, 0]))) {
            XCTAssertEqual($0 as? VectorIndexError, .zeroVector)
        }
        XCTAssertThrowsError(try index.search(query: [0, 0, 0]))
    }

    func testBatchUpsertIsAtomic() throws {
        var index = VectorIndex(dimension: 2)
        XCTAssertThrowsError(try index.upsert(contentsOf: [
            EmbeddedChunk(chunk: chunk("a", 0, "ok"), vector: [1, 0]),
            EmbeddedChunk(chunk: chunk("b", 0, "bad"), vector: [1]),
        ]))
        XCTAssertEqual(index.count, 0)
    }

    func testUpsertReplacesAndRemoveDropsDocument() throws {
        var index = VectorIndex(dimension: 2)
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 0, "v1"), vector: [1, 0]))
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 0, "v2"), vector: [0, 1]))
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 1, "more"), vector: [1, 1]))
        try index.upsert(EmbeddedChunk(chunk: chunk("b", 0, "other"), vector: [1, 0]))
        XCTAssertEqual(index.count, 3)
        XCTAssertEqual(index.documentIDs, ["a", "b"])
        XCTAssertEqual(index.remove(documentID: "a"), 2)
        XCTAssertEqual(index.documentIDs, ["b"])
        let hits = try index.search(query: [0, 1], minimumScore: 0.9)
        XCTAssertTrue(hits.isEmpty)   // replaced/removed vectors are gone
    }

    func testMMRPrefersDiverseEvidenceOverDuplicates() throws {
        var index = VectorIndex(dimension: 3)
        // Two near-identical chunks and one slightly less relevant,
        // clearly different chunk.
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 0, "dup one"),
                                       vector: [1, 0.05, 0]))
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 1, "dup two"),
                                       vector: [1, 0.06, 0]))
        try index.upsert(EmbeddedChunk(chunk: chunk("b", 0, "different"),
                                       vector: [0.8, 0, 0.6]))
        let plain = try index.search(query: [1, 0, 0], topK: 2)
        XCTAssertEqual(plain.map(\.chunk.id), ["a#0", "a#1"])
        let diverse = try index.searchDiverse(query: [1, 0, 0], topK: 2,
                                              lambda: 0.5)
        XCTAssertEqual(diverse.map(\.chunk.id), ["a#0", "b#0"])
    }

    func testContextBlockCapsByWholeChunksWithCitations() {
        let index = VectorIndex(dimension: 2)
        let hits = [
            RetrievalHit(chunk: chunk("notes.md", 0, "first fact"), score: 0.9),
            RetrievalHit(chunk: chunk("notes.md", 1,
                                      String(repeating: "x", count: 200)),
                         score: 0.8),
            RetrievalHit(chunk: chunk("faq.md", 0, "third fact"), score: 0.7),
        ]
        let (text, citations) = index.contextBlock(hits: hits,
                                                   maxCharacters: 80)
        XCTAssertTrue(text.contains("[1] (notes.md) first fact"))
        XCTAssertTrue(text.contains("[2] (faq.md) third fact"))
        XCTAssertFalse(text.contains("xxx"))       // oversized chunk skipped
        XCTAssertEqual(citations, [1: "notes.md#0", 2: "faq.md#0"])
    }

    func testIndexRoundTripsThroughCodable() throws {
        var index = VectorIndex(dimension: 2)
        try index.upsert(EmbeddedChunk(chunk: chunk("a", 0, "x"), vector: [3, 4]))
        let data = try JSONEncoder().encode(index)
        let decoded = try JSONDecoder().decode(VectorIndex.self, from: data)
        XCTAssertEqual(decoded, index)
        let hits = try decoded.search(query: [3, 4])
        XCTAssertEqual(hits.first?.score ?? 0, 1.0, accuracy: 1e-9)
    }
}
