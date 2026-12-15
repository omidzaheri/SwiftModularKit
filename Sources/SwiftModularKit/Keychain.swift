import Foundation
#if canImport(Security)
import Security
#endif

/// When a stored item may be read, mirroring `kSecAttrAccessible*`.
///
/// The `ThisDeviceOnly` variants never leave the device (no iCloud
/// Keychain sync, no migration to a new phone from a backup) — the
/// right choice for session and refresh tokens.
public enum KeychainAccessibility: Sendable, Equatable {
    /// Readable only while the device is unlocked.
    case whenUnlocked
    /// Readable after the first unlock since boot, including in the
    /// background — needed for token refresh while the phone is locked.
    case afterFirstUnlock
    /// Like `whenUnlocked`, but never synced or backed up.
    case whenUnlockedThisDeviceOnly
    /// Like `afterFirstUnlock`, but never synced or backed up.
    case afterFirstUnlockThisDeviceOnly
    /// Readable only while unlocked, and deleted if the passcode is removed.
    case whenPasscodeSetThisDeviceOnly
}

/// A Keychain operation failed with a Security framework status code.
public enum KeychainError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The raw `OSStatus` returned by the Security framework.
    case unexpectedStatus(Int32)

    public var description: String {
        switch self {
        case .unexpectedStatus(let status):
            let hint: String
            switch status {
            case -25300: hint = "item not found (errSecItemNotFound)"
            case -25299: hint = "duplicate item (errSecDuplicateItem)"
            case -25308: hint = "interaction not allowed — device may be locked (errSecInteractionNotAllowed)"
            case -25293: hint = "authentication failed (errSecAuthFailed)"
            case -34018: hint = "missing keychain entitlement (errSecMissingEntitlement)"
            default: hint = "see SecBase.h for this status"
            }
            return "Keychain error \(status): \(hint)"
        }
    }
}

/// The storage engine behind `Keychain`.
///
/// The system implementation talks to the real Keychain; tests and
/// previews can inject `InMemoryKeychainBackend` (or their own stub)
/// so no test ever touches the user's actual keychain.
public protocol KeychainBackend: Sendable {
    /// Creates or replaces the item for `service` + `account`.
    func save(
        _ data: Data,
        service: String,
        account: String,
        accessibility: KeychainAccessibility
    ) throws

    /// Returns the stored data, or `nil` when no such item exists.
    func load(service: String, account: String) throws -> Data?

    /// Removes the item if present. Deleting a missing item succeeds.
    func delete(service: String, account: String) throws
}

/// A small, typed wrapper over the Keychain for secrets like tokens.
///
/// Items are scoped by `service` (usually your bundle ID or app name)
/// and addressed by string keys. `Data`, `String`, and any `Codable`
/// value can be stored; reading a missing key returns `nil` instead
/// of throwing, while real Keychain failures throw `KeychainError`.
///
/// ```swift
/// let keychain = Keychain(service: "com.example.app")
///
/// try keychain.set(refreshToken, forKey: "refreshToken")
/// let token = try keychain.string(forKey: "refreshToken")
///
/// try keychain.set(session, forKey: "session")          // Codable
/// let restored = try keychain.value(forKey: "session", as: Session.self)
///
/// try keychain.removeValue(forKey: "refreshToken")     // on logout
/// ```
public struct Keychain: Sendable {
    /// The service all items are stored under.
    public let service: String
    /// Accessibility applied to every item this instance writes.
    public let accessibility: KeychainAccessibility

    private let backend: any KeychainBackend

    /// Creates a keychain for `service`.
    ///
    /// - Parameters:
    ///   - service: Namespace for the items, typically a bundle ID.
    ///   - accessibility: When items may be read. The default,
    ///     `afterFirstUnlockThisDeviceOnly`, suits auth tokens: they
    ///     survive background refresh while locked, but never sync
    ///     to another device.
    ///   - backend: Storage engine. Defaults to the system Keychain
    ///     on Apple platforms; inject `InMemoryKeychainBackend` in
    ///     tests and previews.
    public init(
        service: String,
        accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
        backend: (any KeychainBackend)? = nil
    ) {
        self.service = service
        self.accessibility = accessibility
        self.backend = backend ?? Self.defaultBackend
    }

    private static var defaultBackend: any KeychainBackend {
        #if canImport(Security)
        SystemKeychainBackend()
        #else
        InMemoryKeychainBackend()
        #endif
    }

    // MARK: - Data

    /// Stores `data` under `key`, replacing any previous value.
    public func set(_ data: Data, forKey key: String) throws {
        try backend.save(data, service: service, account: key, accessibility: accessibility)
    }

    /// The data stored under `key`, or `nil` if there is none.
    public func data(forKey key: String) throws -> Data? {
        try backend.load(service: service, account: key)
    }

    // MARK: - String

    /// Stores `string` (UTF-8) under `key`, replacing any previous value.
    public func set(_ string: String, forKey key: String) throws {
        try set(Data(string.utf8), forKey: key)
    }

    /// The string stored under `key`, or `nil` if there is none
    /// (or the stored bytes are not valid UTF-8).
    public func string(forKey key: String) throws -> String? {
        guard let data = try data(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Codable

    /// Encodes `value` as JSON and stores it under `key`.
    public func set<T: Encodable>(
        _ value: T,
        forKey key: String,
        encoder: JSONEncoder = JSONEncoder()
    ) throws {
        try set(encoder.encode(value), forKey: key)
    }

    /// Decodes the value stored under `key`, or `nil` if there is none.
    /// Throws if stored data exists but does not decode as `T`.
    public func value<T: Decodable>(
        forKey key: String,
        as type: T.Type = T.self,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T? {
        guard let data = try data(forKey: key) else { return nil }
        return try decoder.decode(T.self, from: data)
    }

    // MARK: - Removal

    /// Whether an item exists under `key`.
    public func contains(key: String) throws -> Bool {
        try data(forKey: key) != nil
    }

    /// Removes the item under `key`. Removing a missing key succeeds,
    /// so logout code never needs to check first.
    public func removeValue(forKey key: String) throws {
        try backend.delete(service: service, account: key)
    }
}

/// An in-memory `KeychainBackend` for tests, previews, and platforms
/// without the Security framework.
///
/// **Not secure storage** — values live in plain process memory and
/// vanish on relaunch. Never use it for real secrets in production.
public final class InMemoryKeychainBackend: KeychainBackend, @unchecked Sendable {
    private var storage: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public func save(
        _ data: Data,
        service: String,
        account: String,
        accessibility: KeychainAccessibility
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[Self.storageKey(service: service, account: account)] = data
    }

    public func load(service: String, account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[Self.storageKey(service: service, account: account)]
    }

    public func delete(service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: Self.storageKey(service: service, account: account))
    }

    private static func storageKey(service: String, account: String) -> String {
        // NUL cannot appear in either part in practice, so
        // ("a", "b\0c") can never collide with ("a\0b", "c").
        "\(service)\u{0}\(account)"
    }
}

#if canImport(Security)
/// The real Keychain, via generic-password items in the Security framework.
public struct SystemKeychainBackend: KeychainBackend {
    public init() {}

    public func save(
        _ data: Data,
        service: String,
        account: String,
        accessibility: KeychainAccessibility
    ) throws {
        let query = baseQuery(service: service, account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility.secValue,
        ]

        // Update first so an existing item keeps its identity; only
        // add when there is nothing to update. This avoids the
        // delete-then-add dance (and its brief window with no item).
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery.merge(attributes) { _, new in new }
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func load(service: String, account: String) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return result as? Data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func delete(service: String, account: String) throws {
        let query = baseQuery(service: service, account: account)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

private extension KeychainAccessibility {
    var secValue: CFString {
        switch self {
        case .whenUnlocked:
            return kSecAttrAccessibleWhenUnlocked
        case .afterFirstUnlock:
            return kSecAttrAccessibleAfterFirstUnlock
        case .whenUnlockedThisDeviceOnly:
            return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case .afterFirstUnlockThisDeviceOnly:
            return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        case .whenPasscodeSetThisDeviceOnly:
            return kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        }
    }
}
#endif
