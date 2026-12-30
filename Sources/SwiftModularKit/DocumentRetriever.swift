import Foundation

/// One slice of a document, sized for an embedding model and for a
/// prompt. `startOffset` is in characters from the start of the
/// source document, so a citation can point back at the original.
public struct TextChunk: Sendable, Equatable, Codable, Identifiable {
    public let id: String          // "<documentID>#<index>"
    public let documentID: String
    public let index: Int
    public let startOffset: Int
    public let text: String

    public init(documentID: String, index: Int, startOffset: Int, text: String) {
        self.id = "\(documentID)#\(index)"
        self.documentID = documentID
        self.index = index
        self.startOffset = startOffset
        self.text = text
    }
}

/// Splits documents into overlapping chunks for retrieval-augmented
/// generation. Agent/RAG stacks (the pattern behind trending
/// RAG engines) chunk server-side; an app answering questions over
/// the user's own documents needs the same step on-device, with no
/// dependency and no surprises.
///
/// Boundaries are chosen in order of preference — paragraph break,
/// sentence end, whitespace — inside the back half of each window,
/// so chunks read as whole thoughts instead of mid-word slices.
/// Consecutive chunks overlap, so a fact straddling a boundary is
/// still whole in at least one chunk.
public struct TextChunker: Sendable, Equatable {
    public let maxCharacters: Int
    public let overlapCharacters: Int

    public init(maxCharacters: Int = 1_200, overlapCharacters: Int = 200) {
        self.maxCharacters = max(50, maxCharacters)
        // Overlap must leave forward progress: cap it below the window.
        self.overlapCharacters = min(max(0, overlapCharacters),
                                     self.maxCharacters / 2)
    }

    public func chunks(documentID: String, text: String) -> [TextChunk] {
        let chars = Array(text)
        guard !chars.isEmpty else { return [] }
        if chars.count <= maxCharacters {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? []
                : [TextChunk(documentID: documentID, index: 0,
                             startOffset: 0, text: trimmed)]
        }

        var result: [TextChunk] = []
        var start = 0
        while start < chars.count {
            // Skip leading whitespace so offsets land on real content.
            while start < chars.count, chars[start].isWhitespace { start += 1 }
            guard start < chars.count else { break }

            let hardEnd = min(chars.count, start + maxCharacters)
            let end = hardEnd == chars.count
                ? hardEnd
                : preferredBoundary(in: chars, from: start, hardEnd: hardEnd)

            let slice = String(chars[start..<end])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !slice.isEmpty {
                result.append(TextChunk(documentID: documentID,
                                        index: result.count,
                                        startOffset: start, text: slice))
            }
            if end >= chars.count { break }
            // Step back by the overlap, then forward to a word start so
            // the next chunk does not begin mid-word.
            var next = max(start + 1, end - overlapCharacters)
            while next < end, !chars[next - 1].isWhitespace { next += 1 }
            start = next
        }
        return result
    }

    /// Best cut point in the back half of the window: paragraph break
    /// first, then sentence end, then any whitespace, else the hard end.
    private func preferredBoundary(in chars: [Character],
                                   from start: Int, hardEnd: Int) -> Int {
        let floor = start + maxCharacters / 2
        var paragraph: Int?, sentence: Int?, whitespace: Int?
        var i = hardEnd - 1
        while i > floor {
            if chars[i] == "\n", i > start, chars[i - 1] == "\n" {
                paragraph = paragraph ?? i
                break
            }
            if sentence == nil, ".!?".contains(chars[i]),
               i + 1 < chars.count, chars[i + 1].isWhitespace {
                sentence = i + 1
            }
            if whitespace == nil, chars[i].isWhitespace {
                whitespace = i
            }
            i -= 1
        }
        return paragraph ?? sentence ?? whitespace ?? hardEnd
    }
}

/// A chunk plus the embedding vector your model produced for it.
/// The index never calls a model itself — bring vectors from
/// Core ML, a local model, or an API; ranking stays on-device.
public struct EmbeddedChunk: Sendable, Equatable, Codable, Identifiable {
    public let chunk: TextChunk
    public let vector: [Float]
    public var id: String { chunk.id }

    public init(chunk: TextChunk, vector: [Float]) {
        self.chunk = chunk
        self.vector = vector
    }
}

/// One retrieval hit with the score that ranked it, so a debug HUD
/// (or a citation UI) can show *why* this chunk entered the prompt.
public struct RetrievalHit: Sendable, Equatable {
    public let chunk: TextChunk
    /// Cosine similarity to the query, -1...1.
    public let score: Double
}

public enum VectorIndexError: Error, Equatable, Sendable {
    /// Vector length differs from the index dimension.
    case dimensionMismatch(expected: Int, got: Int)
    /// A zero vector has no direction; cosine similarity is undefined.
    case zeroVector
}

/// In-memory vector index for on-device RAG: cosine top-k search
/// with optional MMR re-ranking so the prompt gets diverse evidence
/// instead of five near-duplicates of the same paragraph.
///
/// Pure `Codable` value type — persist it next to the documents,
/// no database, no network. Ties break by chunk id, so results are
/// deterministic across runs and devices.
public struct VectorIndex: Sendable, Equatable, Codable {
    public let dimension: Int
    public private(set) var entries: [EmbeddedChunk]
    /// L2 norm per entry, kept in sync so search stays a dot product.
    private var norms: [Double]

    public init(dimension: Int) {
        self.dimension = max(1, dimension)
        self.entries = []
        self.norms = []
    }

    public var count: Int { entries.count }
    public var documentIDs: Set<String> { Set(entries.map(\.chunk.documentID)) }

    /// Insert or replace by chunk id (re-embedding a document after
    /// an edit replaces its chunks instead of duplicating them).
    public mutating func upsert(_ embedded: EmbeddedChunk) throws {
        let norm = try validatedNorm(of: embedded.vector)
        if let existing = entries.firstIndex(where: { $0.id == embedded.id }) {
            entries[existing] = embedded
            norms[existing] = norm
        } else {
            entries.append(embedded)
            norms.append(norm)
        }
    }

    public mutating func upsert(contentsOf batch: [EmbeddedChunk]) throws {
        // Validate everything first: a bad vector must not leave a
        // half-applied batch behind.
        for embedded in batch { _ = try validatedNorm(of: embedded.vector) }
        for embedded in batch { try upsert(embedded) }
    }

    /// Drop every chunk of a document (deleted file, revoked access).
    @discardableResult
    public mutating func remove(documentID: String) -> Int {
        let before = entries.count
        var keptEntries: [EmbeddedChunk] = []
        var keptNorms: [Double] = []
        for (entry, norm) in zip(entries, norms)
        where entry.chunk.documentID != documentID {
            keptEntries.append(entry)
            keptNorms.append(norm)
        }
        entries = keptEntries
        norms = keptNorms
        return before - entries.count
    }

    /// Cosine top-k. `minimumScore` filters weak matches instead of
    /// padding the prompt with irrelevant chunks just to fill k.
    public func search(query: [Float], topK: Int = 5,
                       minimumScore: Double = 0.0) throws -> [RetrievalHit] {
        let queryNorm = try validatedNorm(of: query)
        guard topK > 0 else { return [] }
        var hits: [RetrievalHit] = []
        for (entry, norm) in zip(entries, norms) {
            var dot = 0.0
            for (a, b) in zip(query, entry.vector) { dot += Double(a) * Double(b) }
            let score = dot / (queryNorm * norm)
            if score >= minimumScore {
                hits.append(RetrievalHit(chunk: entry.chunk, score: score))
            }
        }
        hits.sort {
            $0.score != $1.score ? $0.score > $1.score : $0.chunk.id < $1.chunk.id
        }
        return Array(hits.prefix(topK))
    }

    /// Maximal Marginal Relevance re-ranking over a wider candidate
    /// pool: each pick balances relevance to the query against
    /// similarity to what is already picked. `lambda` 1 = pure
    /// relevance, 0 = pure diversity; 0.7 is a sane default.
    public func searchDiverse(query: [Float], topK: Int = 5,
                              candidatePool: Int = 20,
                              lambda: Double = 0.7,
                              minimumScore: Double = 0.0) throws -> [RetrievalHit] {
        let pool = try search(query: query,
                              topK: max(topK, candidatePool),
                              minimumScore: minimumScore)
        guard topK > 0, pool.count > 1 else { return Array(pool.prefix(max(0, topK))) }
        let weight = min(1, max(0, lambda))
        let vectorsByID = Dictionary(uniqueKeysWithValues:
            entries.map { ($0.id, $0.vector) })

        var selected: [RetrievalHit] = []
        var remaining = pool
        while selected.count < topK, !remaining.isEmpty {
            var bestIndex = 0
            var bestValue = -Double.infinity
            for (i, candidate) in remaining.enumerated() {
                let redundancy = selected.map {
                    cosine(vectorsByID[candidate.chunk.id] ?? [],
                           vectorsByID[$0.chunk.id] ?? [])
                }.max() ?? 0
                let value = weight * candidate.score
                    - (1 - weight) * redundancy
                if value > bestValue {
                    bestValue = value
                    bestIndex = i
                }
            }
            selected.append(remaining.remove(at: bestIndex))
        }
        return selected
    }

    /// Prompt-ready evidence block with numbered citations:
    /// `[1] (notes.md) chunk text…`. Capped by characters, whole
    /// chunks only — a chunk that does not fit is skipped, never
    /// sliced mid-sentence — and the returned citations map each
    /// number back to its chunk for a sources UI.
    public func contextBlock(hits: [RetrievalHit],
                             maxCharacters: Int = 6_000)
        -> (text: String, citations: [Int: String]) {
        var lines: [String] = []
        var citations: [Int: String] = [:]
        var used = 0
        for hit in hits {
            let number = citations.count + 1
            let line = "[\(number)] (\(hit.chunk.documentID)) \(hit.chunk.text)"
            let cost = line.count + (lines.isEmpty ? 0 : 1)
            guard used + cost <= maxCharacters else { continue }
            lines.append(line)
            citations[number] = hit.chunk.id
            used += cost
        }
        return (lines.joined(separator: "\n"), citations)
    }

    private func validatedNorm(of vector: [Float]) throws -> Double {
        guard vector.count == dimension else {
            throw VectorIndexError.dimensionMismatch(expected: dimension,
                                                     got: vector.count)
        }
        let norm = vector.reduce(0.0) { $0 + Double($1) * Double($1) }
            .squareRoot()
        guard norm > 0 else { throw VectorIndexError.zeroVector }
        return norm
    }

    private func cosine(_ a: [Float], _ b: [Float]) -> Double {
        var dot = 0.0, normA = 0.0, normB = 0.0
        for (x, y) in zip(a, b) {
            dot += Double(x) * Double(y)
            normA += Double(x) * Double(x)
            normB += Double(y) * Double(y)
        }
        let denominator = normA.squareRoot() * normB.squareRoot()
        return denominator > 0 ? dot / denominator : 0
    }
}
