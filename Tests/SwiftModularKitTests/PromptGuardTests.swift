import XCTest
@testable import SwiftModularKit

final class PromptGuardTests: XCTestCase {
    private let guardrail = PromptGuard()

    func testCleanTextIsUnchanged() {
        let text = "Summarise my notes from the meeting on 2027-01-01, order 1234567890123."
        let result = guardrail.redact(text)
        XCTAssertTrue(result.isClean)
        XCTAssertEqual(result.text, text)
        XCTAssertFalse(guardrail.containsSensitive(text))
    }

    func testRedactsProviderAPIKeys() {
        let text = """
        openai sk-proj-abcdefghijklmnopqrstuvwx \
        github ghp_abcdefghijklmnopqrstuvwxyz012345 \
        aws AKIAIOSFODNN7EXAMPLE
        """
        let result = guardrail.redact(text)
        XCTAssertEqual(result.countsByRule["api-key"], 3)
        XCTAssertFalse(result.text.contains("sk-proj"))
        XCTAssertFalse(result.text.contains("ghp_"))
        XCTAssertFalse(result.text.contains("AKIA"))
        XCTAssertTrue(result.text.contains("[REDACTED:api-key]"))
    }

    func testAssignmentKeepsLabelAndDropsValue() {
        let result = guardrail.redact("config: api_key = supersecretvalue123 end")
        XCTAssertEqual(result.text,
                       "config: api_key = [REDACTED:credential-assignment] end")
        XCTAssertEqual(result.findings.count, 1)
    }

    func testBearerJWTIsOneFindingNotTwo() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signaturepart123"
        let result = guardrail.redact("Authorization: Bearer \(jwt)")
        XCTAssertEqual(result.findings.count, 1)
        XCTAssertEqual(result.findings.first?.ruleID, "bearer-token")
        XCTAssertEqual(result.text, "Authorization: Bearer [REDACTED:bearer-token]")
    }

    func testBareJWTIsRedacted() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signaturepart123"
        let result = guardrail.redact("token \(jwt) please")
        XCTAssertEqual(result.findings.map(\.ruleID), ["jwt"])
        XCTAssertFalse(result.text.contains(jwt))
    }

    func testPrivateKeyBlockRedactedWhole() {
        let text = """
        before
        -----BEGIN RSA PRIVATE KEY-----
        MIIBabcdefghijklmnopqrstuvwx
        -----END RSA PRIVATE KEY-----
        after
        """
        let result = guardrail.redact(text)
        XCTAssertEqual(result.findings.map(\.ruleID), ["private-key"])
        XCTAssertTrue(result.text.hasPrefix("before\n[REDACTED:private-key]"))
        XCTAssertTrue(result.text.hasSuffix("after"))
    }

    func testURLPasswordRedactedButHostKept() {
        let result = guardrail.redact("db at postgres://app:hunter2hunter@db.example.com:5432/main")
        XCTAssertEqual(result.findings.map(\.ruleID), ["url-password"])
        XCTAssertEqual(result.text,
                       "db at postgres://app:[REDACTED:url-password]@db.example.com:5432/main")
    }

    func testLuhnValidCardRedactedInvalidNumberKept() {
        let valid = guardrail.redact("pay with 4242 4242 4242 4242 today")
        XCTAssertEqual(valid.findings.map(\.ruleID), ["credit-card"])
        XCTAssertEqual(valid.text, "pay with [REDACTED:credit-card] today")

        // Same shape, fails Luhn — an order/reference number.
        let invalid = guardrail.redact("reference 4242 4242 4242 4241 today")
        XCTAssertTrue(invalid.isClean)
    }

    func testEmailRedacted() {
        let result = guardrail.redact("write to grace.hopper+dev@example.co.uk please")
        XCTAssertEqual(result.findings.map(\.ruleID), ["email"])
        XCTAssertEqual(result.text, "write to [REDACTED:email] please")
    }

    func testMaskedReplacementKeepsLastFourOfCard() {
        let masked = PromptGuard(replacement: .maskedKeepingLast4)
        let result = masked.redact("card 4242-4242-4242-4242")
        XCTAssertEqual(result.text, "card ••••4242")
    }

    func testOffsetsAreCharacterOffsetsAfterEmoji() {
        let text = "🔑🔑 mail me at a@example.com"
        let finding = guardrail.scan(text).first
        XCTAssertEqual(finding?.ruleID, "email")
        // 2 emoji + space + "mail me at " (11) = 14 characters.
        XCTAssertEqual(finding?.start, 14)
        XCTAssertEqual(finding?.length, "a@example.com".count)
    }

    func testFindingsDoNotStoreTheSecret() {
        let secret = "sk-abcdefghijklmnopqrstuvwx"
        let result = guardrail.redact("key \(secret)")
        XCTAssertFalse(String(describing: result.findings).contains(secret))
    }

    func testCustomRuleAndInvalidPatternSkipped() {
        let custom = PromptGuard(rules: [
            .init(id: "internal-id", pattern: #"\bEMP-\d{6}\b"#),
            .init(id: "broken", pattern: "([unclosed"),
        ])
        XCTAssertFalse(custom.rules[1].isValid)
        let result = custom.redact("employee EMP-123456 on leave")
        XCTAssertEqual(result.text, "employee [REDACTED:internal-id] on leave")
    }

    func testMultipleFindingsCountedAndOrdered() {
        let result = guardrail.redact(
            "a@example.com then sk-abcdefghijklmnopqrstuvwx then b@example.org")
        XCTAssertEqual(result.findings.map(\.ruleID),
                       ["email", "api-key", "email"])
        XCTAssertEqual(result.countsByRule, ["email": 2, "api-key": 1])
        XCTAssertEqual(result.findings.map(\.start),
                       result.findings.map(\.start).sorted())
    }
}
