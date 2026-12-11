import Foundation

/// A small, actor-isolated in-memory cache with per-entry time-to-live.
///
/// `AsyncCache` is designed for modular iOS apps: feature modules depend on
/// this tiny target instead of each rolling their own dictionary + lock.
/// Being an `actor`, it is safe to share across concurrent tasks.
///
/// ```swift
/// let cache = AsyncCache<String, Data>(defaultTTL: 60)
/// await cache.set(data, forKey: "avatar")
/// let cached = await cache.value(forKey: "avatar")
/// ```
public actor AsyncCache<Key: Hashable & Sendable, Value: Sendable> {
    private struct Entry {
        let value: Value
        let expiresAt: Date
    }

    private var storage: [Key: Entry] = [:]
    private let defaultTTL: TimeInterval
    private let now: @Sendable () -> Date

    /// Creates a cache.
    /// - Parameters:
    ///   - defaultTTL: Lifetime applied when `set` is called without a TTL.
    ///   - now: Clock used for expiry checks; injectable for tests.
    public init(defaultTTL: TimeInterval = 300, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaultTTL = defaultTTL
        self.now = now
    }

    /// Stores a value, replacing any existing entry for the key.
    public func set(_ value: Value, forKey key: Key, ttl: TimeInterval? = nil) {
        let lifetime = ttl ?? defaultTTL
        storage[key] = Entry(value: value, expiresAt: now().addingTimeInterval(lifetime))
    }

    /// Returns the value for a key, or `nil` if missing or expired.
    /// Expired entries are evicted lazily on access.
    public func value(forKey key: Key) -> Value? {
        guard let entry = storage[key] else { return nil }
        guard entry.expiresAt > now() else {
            storage[key] = nil
            return nil
        }
        return entry.value
    }

    /// Returns the cached value, or computes, stores, and returns it.
    /// Useful for "cache-aside" loading of avatars, configs, and responses.
    public func value(forKey key: Key, ttl: TimeInterval? = nil, load: @Sendable () async throws -> Value) async rethrows -> Value {
        if let cached = value(forKey: key) {
            return cached
        }
        let loaded = try await load()
        set(loaded, forKey: key, ttl: ttl)
        return loaded
    }

    /// Removes a single entry.
    public func removeValue(forKey key: Key) {
        storage[key] = nil
    }

    /// Removes every entry.
    public func removeAll() {
        storage.removeAll()
    }

    /// Number of stored entries, including not-yet-evicted expired ones.
    public var count: Int { storage.count }
}
