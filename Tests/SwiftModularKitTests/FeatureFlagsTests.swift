import XCTest
@testable import SwiftModularKit

final class FeatureFlagsTests: XCTestCase {
    func testDefaultAppliesWhenNothingElseSet() {
        let flags = FeatureFlags(defaults: ["ai_summary": .bool(true)])
        XCTAssertTrue(flags.isEnabled("ai_summary"))
        XCTAssertEqual(flags.evaluate("ai_summary").reason, .defaultValue)
    }

    func testUnknownKeyIsDisabledAndReported() {
        let flags = FeatureFlags()
        XCTAssertFalse(flags.isEnabled("nope"))
        XCTAssertEqual(flags.evaluate("nope").reason, .unknownKey)
        XCTAssertNil(flags.evaluate("nope").value)
    }

    func testRemoteValueBeatsDefaultAndActsAsKillSwitch() {
        let flags = FeatureFlags(defaults: ["ai_summary": .bool(true)])
        flags.setRemoteValues(["ai_summary": .bool(false)])
        XCTAssertFalse(flags.isEnabled("ai_summary"))
        XCTAssertEqual(flags.evaluate("ai_summary").reason, .remote)
    }

    func testLocalOverrideBeatsRemoteAndClearingRestoresIt() {
        let flags = FeatureFlags(defaults: ["ai_summary": .bool(false)])
        flags.setRemoteValues(["ai_summary": .bool(false)])
        flags.setOverride(.bool(true), forKey: "ai_summary")
        XCTAssertTrue(flags.isEnabled("ai_summary"))
        XCTAssertEqual(flags.evaluate("ai_summary").reason, .localOverride)

        flags.setOverride(nil, forKey: "ai_summary")
        XCTAssertFalse(flags.isEnabled("ai_summary"))
    }

    func testClearAllOverrides() {
        let flags = FeatureFlags(defaults: ["a": .bool(false), "b": .bool(false)])
        flags.setOverride(.bool(true), forKey: "a")
        flags.setOverride(.bool(true), forKey: "b")
        flags.clearAllOverrides()
        XCTAssertFalse(flags.isEnabled("a"))
        XCTAssertFalse(flags.isEnabled("b"))
    }

    func testTypedValuesAndFallbacks() {
        let flags = FeatureFlags(defaults: [
            "limit": .int(20),
            "threshold": .double(0.75),
            "model": .string("mini")
        ])
        XCTAssertEqual(flags.intValue("limit"), 20)
        XCTAssertEqual(flags.doubleValue("threshold"), 0.75)
        XCTAssertEqual(flags.doubleValue("limit"), 20) // int widens
        XCTAssertEqual(flags.stringValue("model"), "mini")
        XCTAssertEqual(flags.intValue("missing", default: 5), 5)
        XCTAssertEqual(flags.stringValue("limit", default: "x"), "x")
    }

    func testBucketIsStableAndInRange() {
        for user in ["u1", "u2", "someone@example.com", ""] {
            let bucket = FeatureFlags.bucket(forKey: "ai_summary", userID: user)
            XCTAssertEqual(bucket, FeatureFlags.bucket(forKey: "ai_summary", userID: user))
            XCTAssertTrue((0..<10_000).contains(bucket))
        }
        // Different flags bucket the same user independently.
        XCTAssertNotEqual(
            FeatureFlags.bucket(forKey: "flag_a", userID: "u1"),
            FeatureFlags.bucket(forKey: "flag_b", userID: "u1")
        )
    }

    func testRolloutZeroAndHundred() {
        let flags = FeatureFlags(defaults: ["f": .bool(false)])
        flags.setRollout(percent: 0, forKey: "f")
        XCTAssertFalse(flags.isEnabled("f", userID: "u1"))
        XCTAssertEqual(flags.evaluate("f", userID: "u1").reason, .rolloutExcluded)

        flags.setRollout(percent: 100, forKey: "f")
        XCTAssertTrue(flags.isEnabled("f", userID: "u1"))
        XCTAssertEqual(flags.evaluate("f", userID: "u1").reason, .rolloutIncluded)
    }

    func testRolloutIsMonotonicWhenPercentRises() {
        let flags = FeatureFlags(defaults: ["f": .bool(false)])
        let users = (0..<200).map { "user-\($0)" }
        flags.setRollout(percent: 10, forKey: "f")
        let early = Set(users.filter { flags.isEnabled("f", userID: $0) })
        flags.setRollout(percent: 50, forKey: "f")
        let later = Set(users.filter { flags.isEnabled("f", userID: $0) })
        XCTAssertTrue(early.isSubset(of: later), "raising rollout must never remove users")
        XCTAssertGreaterThan(later.count, early.count)
    }

    func testRolloutRoughlyMatchesPercent() {
        let flags = FeatureFlags(defaults: ["f": .bool(false)])
        flags.setRollout(percent: 25, forKey: "f")
        let included = (0..<2_000).filter { flags.isEnabled("f", userID: "user-\($0)") }.count
        XCTAssertTrue((350...650).contains(included), "expected ~500, got \(included)")
    }

    func testRolloutNeedsUserIDAndRemoteBeatsRollout() {
        let flags = FeatureFlags(defaults: ["f": .bool(false)])
        flags.setRollout(percent: 100, forKey: "f")
        XCTAssertFalse(flags.isEnabled("f")) // no user -> default
        flags.setRemoteValues(["f": .bool(false)])
        XCTAssertFalse(flags.isEnabled("f", userID: "u1")) // kill switch wins
    }

    func testRolloutPercentIsClampedAndRemovable() {
        let flags = FeatureFlags(defaults: ["f": .bool(false)])
        flags.setRollout(percent: 250, forKey: "f")
        XCTAssertTrue(flags.isEnabled("f", userID: "u1"))
        flags.setRollout(percent: nil, forKey: "f")
        XCTAssertFalse(flags.isEnabled("f", userID: "u1"))
    }

    func testRegisterDefaultAfterInit() {
        let flags = FeatureFlags()
        flags.registerDefault(.bool(true), forKey: "late")
        XCTAssertTrue(flags.isEnabled("late"))
    }

    func testUserDefaultsOverrideStoreRoundTrips() throws {
        let suite = "FeatureFlagsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsFlagOverrideStore(defaults: defaults)

        store.setOverride(.bool(true), forKey: "a")
        store.setOverride(.int(3), forKey: "b")
        store.setOverride(.string("x"), forKey: "c")
        XCTAssertEqual(store.override(forKey: "a"), .bool(true))
        XCTAssertEqual(store.override(forKey: "b"), .int(3))
        XCTAssertEqual(store.override(forKey: "c"), .string("x"))
        XCTAssertEqual(store.allOverrides().count, 3)

        store.setOverride(nil, forKey: "a")
        XCTAssertNil(store.override(forKey: "a"))
    }
}
