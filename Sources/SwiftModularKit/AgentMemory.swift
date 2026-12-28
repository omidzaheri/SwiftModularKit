import Foundation

/// One thing an agent should remember between sessions: a fact, a
/// preference, a decision. `importance` is clamped to `0...1` and
/// tags are normalised to lowercase, so `"Swift"` and `"swift"` are
/// the same tag everywhere downstream.
public struct MemoryEntry: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public var text: String
    public var tags: Set<String>
    /// 0 = trivia, 1 = never forget this.
    public var importance: Double
    public let createdAt: Date
    public var lastAccessedAt: Date?
    public var accessCount: Int
    public var expiresAt: Date?

    public init(id: String,
                text: String,
                tags: Set<String> = [],
                importance: Double = 0.5,
                createdAt: Date,
                expiresAt: Date? = nil) {
        self.id = id
        self.text = text
        self.tags = Set(tags.map(AgentMemory.normaliseTag).filter { !$0.isEmpty })
        self.importance = min(1, max(0, importance))
        self.createdAt = createdAt
        self.lastAccessedAt = nil
        self.accessCount = 0
        self.expiresAt = expiresAt
    }

    public func isExpired(at date: Date) -> Bool {
        guard let expiresAt else { return false }
        return date >= expiresAt
    }
}

/// What `remember` did, so the caller can tell "stored" from
/// "already knew that" — and which entries capacity eviction dropped.
public struct MemoryRememberResult: Sendable, Equatable {
    public let entry: MemoryEntry
    /// True when the same fact (normalised text) already existed and
    /// was merged instead of duplicated.
    public let wasDuplicate: Bool
    public let evictedIDs: [String]
}

/// One recalled memory with the score that ranked it, so a debug HUD
/// can show *why* this memory entered the prompt.
public struct MemoryRecall: Sendable, Equatable {
    public let entry: MemoryEntry
    /// 0...~1.5. Query-token overlap, boosted by tag matches,
    /// importance, and recency decay.
    public let score: Double
    public let matchedTokens: [String]
}

/// Durable, searchable memory for an on-device agent — the local
/// half of the "agent memory" pattern trending in agent tooling:
/// servers keep searchable session history, an app that runs its
/// agent on-device needs the same recall without a round trip.
///
/// It is a pure value type: no database, no embeddings, no clock of
/// its own (every call takes `at:`), and `Codable` so you persist it
/// wherever you like. Ranking is deliberately explainable —
/// token overlap × importance × recency decay — not a black box.
public struct AgentMemory: Sendable, Equatable, Codable {
    /// Maximum live entries; remembering past this evicts the
    /// lowest-retention entries (old, unimportant, never recalled).
    public let capacity: Int
    /// Seconds for a memory's recency weight to halve. Importance
    /// still counts after recency fades, so a critical old fact can
    /// outrank fresh trivia.
    public let halfLife: TimeInterval
    public private(set) var entries: [MemoryEntry]

    public init(capacity: Int = 500,
                halfLife: TimeInterval = 7 * 24 * 3600,
                entries: [MemoryEntry] = []) {
        self.capacity = max(1, capacity)
        self.halfLife = max(1, halfLife)
        self.entries = entries
    }

    public var count: Int { entries.count }

    // MARK: - Remember

    /// Store a fact. Remembering the same fact again (text equal
    /// after case/whitespace normalisation) merges instead of
    /// duplicating: tags union, importance takes the max, expiry
    /// extends to the later date. Empty text is ignored and returns
    /// the would-be entry with `wasDuplicate == false` and stores
    /// nothing — check `count` if that matters to you.
    @discardableResult
    public mutating func remember(_ text: String,
                                  id: String? = nil,
                                  tags: Set<String> = [],
                                  importance: Double = 0.5,
                                  ttl: TimeInterval? = nil,
                                  at date: Date = Date()) -> MemoryRememberResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = MemoryEntry(
            id: id ?? UUID().uuidString,
            text: trimmed,
            tags: tags,
            importance: importance,
            createdAt: date,
            expiresAt: ttl.map { date.addingTimeInterval(max(0, $0)) }
        )
        guard !trimmed.isEmpty else {
            return MemoryRememberResult(entry: candidate,
                                        wasDuplicate: false,
                                        evictedIDs: [])
        }

        pruneExpired(at: date)

        if let index = entries.firstIndex(where: {
            Self.normaliseText($0.text) == Self.normaliseText(trimmed)
        }) {
            entries[index].tags.formUnion(candidate.tags)
            entries[index].importance = max(entries[index].importance,
                                            candidate.importance)
            if let newExpiry = candidate.expiresAt {
                entries[index].expiresAt = max(entries[index].expiresAt ?? newExpiry,
                                               newExpiry)
            }
            return MemoryRememberResult(entry: entries[index],
                                        wasDuplicate: true,
                                        evictedIDs: [])
        }

        entries.append(candidate)
        var evicted: [String] = []
        while entries.count > capacity {
            // Never evict the entry just added if anything else can go.
            let pool = entries.count > 1
                ? entries.filter { $0.id != candidate.id }
                : entries
            guard let victim = pool.min(by: {
                retention(of: $0, at: date) < retention(of: $1, at: date)
            }) else { break }
            entries.removeAll { $0.id == victim.id }
            evicted.append(victim.id)
        }
        return MemoryRememberResult(entry: candidate,
                                    wasDuplicate: false,
                                    evictedIDs: evicted)
    }

    // MARK: - Recall

    /// Rank live memories for a query and mark the winners accessed
    /// (which feeds future retention). With an empty query this is
    /// "most important recent things first". Pass `tags` to require
    /// at least one matching tag. Expired entries never recall.
    public mutating func recall(_ query: String,
                                limit: Int = 5,
                                tags: Set<String> = [],
                                at date: Date = Date()) -> [MemoryRecall] {
        pruneExpired(at: date)
        let wantedTags = Set(tags.map(Self.normaliseTag).filter { !$0.isEmpty })
        let queryTokens = Self.tokenise(query)

        var scored: [(index: Int, recall: MemoryRecall)] = []
        for (index, entry) in entries.enumerated() {
            if !wantedTags.isEmpty, entry.tags.isDisjoint(with: wantedTags) {
                continue
            }
            let entryTokens = Self.tokenise(entry.text)
            let matched = queryTokens.intersection(entryTokens)
            let tagMatched = queryTokens.intersection(entry.tags)
            // A real query must match something; no match, no recall.
            if !queryTokens.isEmpty, matched.isEmpty, tagMatched.isEmpty {
                continue
            }
            let overlap = queryTokens.isEmpty
                ? 0.5
                : Double(matched.count) / Double(queryTokens.count)
            let tagBoost = queryTokens.isEmpty
                ? 0
                : 0.25 * Double(tagMatched.count) / Double(queryTokens.count)
            let score = (overlap + tagBoost)
                * (0.5 + entry.importance)
                * recencyWeight(of: entry, at: date)
            scored.append((index, MemoryRecall(
                entry: entry,
                score: score,
                matchedTokens: matched.union(tagMatched).sorted()
            )))
        }

        let winners = scored
            .sorted { $0.recall.score > $1.recall.score }
            .prefix(max(0, limit))

        var results: [MemoryRecall] = []
        for winner in winners {
            entries[winner.index].accessCount += 1
            entries[winner.index].lastAccessedAt = date
            results.append(MemoryRecall(entry: entries[winner.index],
                                        score: winner.recall.score,
                                        matchedTokens: winner.recall.matchedTokens))
        }
        return results
    }

    /// The recalled memories as a prompt-ready bullet block, capped
    /// at `maxCharacters` so memory can never blow the context
    /// window. Whole bullets only — a memory is never cut mid-fact.
    public mutating func contextBlock(for query: String,
                                      limit: Int = 5,
                                      maxCharacters: Int = 1_000,
                                      at date: Date = Date()) -> String {
        let header = "Relevant memories:"
        var lines = [header]
        var used = header.count
        for recall in recall(query, limit: limit, at: date) {
            let line = "- \(recall.entry.text)"
            guard used + 1 + line.count <= maxCharacters else { continue }
            lines.append(line)
            used += 1 + line.count
        }
        return lines.count > 1 ? lines.joined(separator: "\n") : ""
    }

    // MARK: - Forget

    @discardableResult
    public mutating func forget(id: String) -> Bool {
        let before = entries.count
        entries.removeAll { $0.id == id }
        return entries.count != before
    }

    /// Forget everything carrying a tag — "forget my health data"
    /// should be one call, not a search-and-delete loop.
    @discardableResult
    public mutating func forget(tag: String) -> Int {
        let normalised = Self.normaliseTag(tag)
        let before = entries.count
        entries.removeAll { $0.tags.contains(normalised) }
        return before - entries.count
    }

    /// Drop expired entries; returns how many went. Called for you
    /// by `remember`/`recall`, exposed for a periodic cleanup.
    @discardableResult
    public mutating func pruneExpired(at date: Date = Date()) -> Int {
        let before = entries.count
        entries.removeAll { $0.isExpired(at: date) }
        return before - entries.count
    }

    // MARK: - Scoring internals

    private func recencyWeight(of entry: MemoryEntry, at date: Date) -> Double {
        let reference = entry.lastAccessedAt ?? entry.createdAt
        let age = max(0, date.timeIntervalSince(reference))
        // Floor of 0.3: recency fades, it never zeroes a memory out —
        // otherwise a critical old fact could never outrank fresh trivia.
        return 0.3 + 0.7 * pow(0.5, age / halfLife)
    }

    /// How worth keeping an entry is when capacity forces a choice:
    /// importance and recency, plus a small bonus per recall
    /// (capped, so one hot memory cannot crowd out everything).
    private func retention(of entry: MemoryEntry, at date: Date) -> Double {
        (0.5 + entry.importance) * recencyWeight(of: entry, at: date)
            + min(0.5, 0.05 * Double(entry.accessCount))
    }

    // MARK: - Normalisation

    static func normaliseTag(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func normaliseText(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
    }

    static func tokenise(_ text: String) -> Set<String> {
        Set(text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count > 1 })
    }
}
