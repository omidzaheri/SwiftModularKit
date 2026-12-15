import XCTest
@testable import SwiftModularKit

private struct Session: Codable, Equatable {
    let userID: String
    let refreshToken: String
    let expiresAt: Date
}

/// Records every call and can be told to fail, so tests can verify
/// exactly what `Keychain` asks its backend to do.
private final class RecordingBackend: KeychainBackend, @unchecked Sendable {
    private(set) var saves: [(data: Data, service: String, account: String, accessibility: KeychainAccessibility)] = []
    var errorToThrow: Error?

    func save(
        _ data: Data,
        service: String,
        account: String,
        accessibility: KeychainAccessibility
    ) throws {
        if let errorToThrow { throw errorToThrow }
        saves.append((data, service, account, accessibility))
    }

    func load(service: String, account: String) throws -> Data? {
        if let errorToThrow { throw errorToThrow }
        return saves.last { $0.service == service && $0.account == account }?.data
    }

    func delete(service: String, account: String) throws {
        if let errorToThrow { throw errorToThrow }
        saves.removeAll { $0.service == service && $0.account == account }
    }
}

final class KeychainTests: XCTestCase {
    private func makeKeychain(
        service: String = "com.example.app",
        backend: InMemoryKeychainBackend = InMemoryKeychainBackend()
    ) -> Keychain {
        Keychain(service: service, backend: backend)
    }

    func testDataRoundTripAndOverwrite() throws {
        let keychain = makeKeychain()
        try keychain.set(Data([1, 2, 3]), forKey: "key")
        XCTAssertEqual(try keychain.data(forKey: "key"), Data([1, 2, 3]))

        try keychain.set(Data([9]), forKey: "key")
        XCTAssertEqual(try keychain.data(forKey: "key"), Data([9]))
    }

    func testMissingKeyReturnsNil() throws {
        let keychain = makeKeychain()
        XCTAssertNil(try keychain.data(forKey: "nope"))
        XCTAssertNil(try keychain.string(forKey: "nope"))
        XCTAssertNil(try keychain.value(forKey: "nope", as: Session.self))
        XCTAssertFalse(try keychain.contains(key: "nope"))
    }

    func testStringRoundTrip() throws {
        let keychain = makeKeychain()
        try keychain.set("s3cret-token", forKey: "refreshToken")
        XCTAssertEqual(try keychain.string(forKey: "refreshToken"), "s3cret-token")
        XCTAssertTrue(try keychain.contains(key: "refreshToken"))
    }

    func testCodableRoundTrip() throws {
        let keychain = makeKeychain()
        let session = Session(
            userID: "42",
            refreshToken: "abc",
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try keychain.set(session, forKey: "session")
        XCTAssertEqual(try keychain.value(forKey: "session", as: Session.self), session)
    }

    func testCorruptedCodableDataThrows() throws {
        let keychain = makeKeychain()
        try keychain.set(Data("not json".utf8), forKey: "session")
        XCTAssertThrowsError(try keychain.value(forKey: "session", as: Session.self))
    }

    func testRemoveValueAndRemovingMissingKeySucceeds() throws {
        let keychain = makeKeychain()
        try keychain.set("token", forKey: "refreshToken")
        try keychain.removeValue(forKey: "refreshToken")
        XCTAssertNil(try keychain.string(forKey: "refreshToken"))
        // Logout code must not need to check first.
        XCTAssertNoThrow(try keychain.removeValue(forKey: "refreshToken"))
    }

    func testServicesAreIsolatedOnSharedBackend() throws {
        let backend = InMemoryKeychainBackend()
        let app = makeKeychain(service: "com.example.app", backend: backend)
        let widget = makeKeychain(service: "com.example.app.widget", backend: backend)

        try app.set("app-token", forKey: "token")
        XCTAssertNil(try widget.string(forKey: "token"))

        try widget.set("widget-token", forKey: "token")
        XCTAssertEqual(try app.string(forKey: "token"), "app-token")
        XCTAssertEqual(try widget.string(forKey: "token"), "widget-token")
    }

    func testAccessibilityAndServiceReachBackend() throws {
        let backend = RecordingBackend()
        let keychain = Keychain(
            service: "com.example.app",
            accessibility: .whenPasscodeSetThisDeviceOnly,
            backend: backend
        )
        try keychain.set("token", forKey: "refreshToken")

        XCTAssertEqual(backend.saves.count, 1)
        XCTAssertEqual(backend.saves.first?.service, "com.example.app")
        XCTAssertEqual(backend.saves.first?.account, "refreshToken")
        XCTAssertEqual(backend.saves.first?.accessibility, .whenPasscodeSetThisDeviceOnly)
    }

    func testDefaultAccessibilityIsAfterFirstUnlockThisDeviceOnly() throws {
        let backend = RecordingBackend()
        let keychain = Keychain(service: "com.example.app", backend: backend)
        try keychain.set("token", forKey: "refreshToken")
        XCTAssertEqual(
            backend.saves.first?.accessibility,
            .afterFirstUnlockThisDeviceOnly
        )
    }

    func testBackendErrorsPropagate() {
        let backend = RecordingBackend()
        backend.errorToThrow = KeychainError.unexpectedStatus(-25308)
        let keychain = Keychain(service: "com.example.app", backend: backend)

        XCTAssertThrowsError(try keychain.set("token", forKey: "k")) { error in
            XCTAssertEqual(error as? KeychainError, .unexpectedStatus(-25308))
        }
        XCTAssertThrowsError(try keychain.string(forKey: "k"))
        XCTAssertThrowsError(try keychain.removeValue(forKey: "k"))
    }

    func testErrorDescriptionNamesKnownStatuses() {
        XCTAssertTrue(
            KeychainError.unexpectedStatus(-25308).description
                .contains("errSecInteractionNotAllowed")
        )
        XCTAssertTrue(
            KeychainError.unexpectedStatus(-9999).description.contains("-9999")
        )
    }

    #if !canImport(Security)
    func testDefaultBackendRoundTripsWithoutSecurityFramework() throws {
        // On Linux there is no system Keychain, so the default
        // backend falls back to memory; on Apple platforms this
        // would touch the real keychain and is skipped.
        let keychain = Keychain(service: "com.example.tests")
        try keychain.set("token", forKey: "refreshToken")
        XCTAssertEqual(try keychain.string(forKey: "refreshToken"), "token")
    }
    #endif
}
