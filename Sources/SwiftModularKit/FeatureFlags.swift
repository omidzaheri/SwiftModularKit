import Foundation

/// A typed feature-flag value. Flags are not only on/off: a rollout
/// often needs a limit, a model name, or a threshold alongside the
/// switch, so all four shapes travel through the same evaluation.
public enum FlagValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// Why a flag evaluated the way it did — the first question anyone
/// asks when a feature is unexpectedly on (or off) for one user.
public enum FlagEvaluationReason: Sendable, Equatable {
    /// A local override (debug menu, QA, support) decided it.
    case localOverride
    /// A value fetched from the remote config decided it.
    case remote
    /// The percentage rollout included this user.
    case rolloutIncluded
    /// The percentage rollout excluded this user; default applies.
    case rolloutExcluded
    /// Nothing else applied; the registered default decided it.
    case defaultValue
    /// The key was never registered and has no value anywhere.
    case unknownKey
}

public struct FlagEvaluation: Sendable, Equatable {
    public let key: String
    public let value: FlagValue?
    public let reason: FlagEvaluationReason

    public init(key: String, value: FlagValue?, reason: FlagEvaluationReason) {
        self.key = key
        self.value = value
        self.reason = reason
    }
}

/// Where local overrides persist between launches. Inject the
/// in-memory store in tests; use ``UserDefaultsFlagOverrideStore``
/// in the app so a debug-menu toggle survives a restart.
public protocol FlagOverrideStore: Sendable {
    func override(forKey key: String) -> FlagValue?
    func setOverride(_ value: FlagValue?, forKey key: String)
    func allOverrides() -> [String: FlagValue]
}

/// Overrides kept in memory only. Thread-safe.
public final class InMemoryFlagOverrideStore: FlagOverrideStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: FlagValue] = [:]

    public init(overrides: [String: FlagValue] = [:]) {
        storage = overrides
    }

    public func override(forKey key: String) -> FlagValue? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func setOverride(_ value: FlagValue?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
    }

    public func allOverrides() -> [String: FlagValue] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Overrides persisted in `UserDefaults`, namespaced by `prefix` so
/// they never collide with the app's own keys.
public final class UserDefaultsFlagOverrideStore: FlagOverrideStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let prefix: String

    public init(defaults: UserDefaults = .standard, prefix: String = "featureFlag.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    public func override(forKey key: String) -> FlagValue? {
        guard let raw = defaults.dictionary(forKey: prefix + key),
              let type = raw["type"] as? String else { return nil }
        switch type {
        case "bool": return (raw["value"] as? Bool).map(FlagValue.bool)
        case "int": return (raw["value"] as? Int).map(FlagValue.int)
        case "double": return (raw["value"] as? Double).map(FlagValue.double)
        case "string": return (raw["value"] as? String).map(FlagValue.string)
        default: return nil
        }
    }

    public func setOverride(_ value: FlagValue?, forKey key: String) {
        guard let value else {
            defaults.removeObject(forKey: prefix + key)
            return
        }
        let raw: [String: Any]
        switch value {
        case .bool(let v): raw = ["type": "bool", "value": v]
        case .int(let v): raw = ["type": "int", "value": v]
        case .double(let v): raw = ["type": "double", "value": v]
        case .string(let v): raw = ["type": "string", "value": v]
        }
        defaults.set(raw, forKey: prefix + key)
    }

    public func allOverrides() -> [String: FlagValue] {
        var result: [String: FlagValue] = [:]
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let flagKey = String(key.dropFirst(prefix.count))
            if let value = override(forKey: flagKey) {
                result[flagKey] = value
            }
        }
        return result
    }
}

/// Feature flags with local overrides, remote values, and a
/// deterministic percentage rollout — the kill switch and gradual
/// ramp every AI feature needs before it meets real users.
///
/// Evaluation order, first match wins:
///
/// 1. **Local override** — debug menu / QA always wins.
/// 2. **Remote value** — fetched config; this is the kill switch.
/// 3. **Percentage rollout** — for boolean flags, a stable hash of
///    `key + userID` decides inclusion, so the same user always
///    lands on the same side and raising the percentage only ever
///    *adds* users.
/// 4. **Registered default** — what ships in the binary.
///
/// ```swift
/// let flags = FeatureFlags(defaults: ["ai_summary": .bool(false)])
/// flags.setRollout(percent: 10, forKey: "ai_summary")
/// if flags.isEnabled("ai_summary", userID: user.id) { ... }
///
/// // Something is wrong in production: kill it remotely, no release.
/// flags.setRemoteValues(["ai_summary": .bool(false)])
/// ```
public final class FeatureFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var defaults: [String: FlagValue]
    private var remoteValues: [String: FlagValue] = [:]
    private var rollouts: [String: Double] = [:]
    private let overrideStore: FlagOverrideStore

    public init(
        defaults: [String: FlagValue] = [:],
        overrideStore: FlagOverrideStore = InMemoryFlagOverrideStore()
    ) {
        self.defaults = defaults
        self.overrideStore = overrideStore
    }

    // MARK: Registration & configuration

    /// Register (or replace) the shipped default for a key.
    public func registerDefault(_ value: FlagValue, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        defaults[key] = value
    }

    /// Replace all remote values, e.g. after fetching remote config.
    /// Keys absent from `values` fall back to rollout/default.
    public func setRemoteValues(_ values: [String: FlagValue]) {
        lock.lock()
        defer { lock.unlock() }
        remoteValues = values
    }

    /// Set a local override; pass `nil` to clear it. Overrides beat
    /// remote values, which is what makes a debug menu trustworthy.
    public func setOverride(_ value: FlagValue?, forKey key: String) {
        overrideStore.setOverride(value, forKey: key)
    }

    public func clearAllOverrides() {
        for key in overrideStore.allOverrides().keys {
            overrideStore.setOverride(nil, forKey: key)
        }
    }

    /// Roll a boolean flag out to `percent` (0–100) of users.
    /// Pass `nil` to remove the rollout. Values are clamped.
    public func setRollout(percent: Double?, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        rollouts[key] = percent.map { min(100, max(0, $0)) }
    }

    // MARK: Evaluation

    /// Stable bucket in `0..<10_000` for a user and flag, from an
    /// FNV-1a hash of `key:userID`. Deterministic across launches
    /// and devices — unlike `Hasher`, which is seeded per process.
    public static func bucket(forKey key: String, userID: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(key):\(userID)".utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int(hash % 10_000)
    }

    public func evaluate(_ key: String, userID: String? = nil) -> FlagEvaluation {
        if let override = overrideStore.override(forKey: key) {
            return FlagEvaluation(key: key, value: override, reason: .localOverride)
        }
        lock.lock()
        let remote = remoteValues[key]
        let rollout = rollouts[key]
        let fallback = defaults[key]
        lock.unlock()

        if let remote {
            return FlagEvaluation(key: key, value: remote, reason: .remote)
        }
        if let rollout, let userID {
            let included = Double(Self.bucket(forKey: key, userID: userID)) < rollout * 100
            if included {
                return FlagEvaluation(key: key, value: .bool(true), reason: .rolloutIncluded)
            }
            return FlagEvaluation(key: key, value: fallback ?? .bool(false), reason: .rolloutExcluded)
        }
        if let fallback {
            return FlagEvaluation(key: key, value: fallback, reason: .defaultValue)
        }
        return FlagEvaluation(key: key, value: nil, reason: .unknownKey)
    }

    /// Boolean convenience: unknown or non-boolean keys are `false`.
    public func isEnabled(_ key: String, userID: String? = nil) -> Bool {
        evaluate(key, userID: userID).value?.boolValue ?? false
    }

    public func intValue(_ key: String, default fallback: Int = 0) -> Int {
        evaluate(key).value?.intValue ?? fallback
    }

    public func doubleValue(_ key: String, default fallback: Double = 0) -> Double {
        evaluate(key).value?.doubleValue ?? fallback
    }

    public func stringValue(_ key: String, default fallback: String = "") -> String {
        evaluate(key).value?.stringValue ?? fallback
    }
}
