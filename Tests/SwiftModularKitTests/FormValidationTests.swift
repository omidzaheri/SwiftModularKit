import XCTest
@testable import SwiftModularKit

final class FormValidationTests: XCTestCase {

    // MARK: - Required / length

    func testRequiredRejectsEmptyAndWhitespaceOnly() {
        let rule = ValidationRule<String>.required()
        XCTAssertFalse(rule.isSatisfied(by: ""))
        XCTAssertFalse(rule.isSatisfied(by: "   \n\t "))
        XCTAssertTrue(rule.isSatisfied(by: " Grace "))
        XCTAssertEqual(rule.error(for: ""), "This field is required")
        XCTAssertNil(rule.error(for: "Grace"))
    }

    func testMinAndMaxLengthCountCharactersAsWritten() {
        let min = ValidationRule<String>.minLength(8)
        XCTAssertFalse(min.isSatisfied(by: "short"))
        XCTAssertTrue(min.isSatisfied(by: "long enough"))
        XCTAssertEqual(min.message, "Must be at least 8 characters")

        let max = ValidationRule<String>.maxLength(5, message: "Too long")
        XCTAssertTrue(max.isSatisfied(by: "12345"))
        XCTAssertFalse(max.isSatisfied(by: "123456"))
        XCTAssertEqual(max.error(for: "123456"), "Too long")
    }

    // MARK: - Email

    func testEmailAcceptsOrdinaryAddresses() {
        let rule = ValidationRule<String>.email()
        XCTAssertTrue(rule.isSatisfied(by: "grace@example.com"))
        XCTAssertTrue(rule.isSatisfied(by: "first.last+tag@sub.example.co"))
        XCTAssertTrue(rule.isSatisfied(by: " grace@example.com "))
    }

    func testEmailRejectsMalformedAddresses() {
        let rule = ValidationRule<String>.email()
        for bad in [
            "",
            "grace",
            "grace@",
            "@example.com",
            "grace@example",        // no dot in domain
            "grace@example.c",      // TLD too short
            "grace@@example.com",
            "grace @example.com",   // space inside
            "grace@-example.com",   // label starts with hyphen
            "grace@example..com",   // empty label
            "grace@exam_ple.com",   // underscore in domain
        ] {
            XCTAssertFalse(rule.isSatisfied(by: bad), "should reject \(bad)")
        }
    }

    // MARK: - Pattern

    func testPatternMustMatchTheWholeValue() {
        let rule = ValidationRule<String>.matches(
            pattern: "[0-9]{4}",
            message: "Enter the 4-digit code"
        )
        XCTAssertTrue(rule.isSatisfied(by: "1234"))
        XCTAssertFalse(rule.isSatisfied(by: "12345"))  // partial match is not enough
        XCTAssertFalse(rule.isSatisfied(by: "12a4"))
    }

    func testInvalidPatternFailsClosed() {
        let rule = ValidationRule<String>.matches(pattern: "([", message: "Bad")
        XCTAssertFalse(rule.isSatisfied(by: "anything"))
    }

    // MARK: - Character classes / password

    func testCharacterClassRules() {
        XCTAssertTrue(ValidationRule<String>.containsUppercase().isSatisfied(by: "aB"))
        XCTAssertFalse(ValidationRule<String>.containsUppercase().isSatisfied(by: "ab1"))
        XCTAssertTrue(ValidationRule<String>.containsLowercase().isSatisfied(by: "Ab"))
        XCTAssertFalse(ValidationRule<String>.containsLowercase().isSatisfied(by: "AB1"))
        XCTAssertTrue(ValidationRule<String>.containsDigit().isSatisfied(by: "ab1"))
        XCTAssertFalse(ValidationRule<String>.containsDigit().isSatisfied(by: "abc"))
    }

    func testPasswordValidatorReportsEveryUnmetRequirement() {
        let validator = Validator<String>.password()
        let result = validator.validate("abc")
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.errors, [
            "Must be at least 8 characters",
            "Must contain an uppercase letter",
            "Must contain a number",
        ])
        XCTAssertEqual(result.firstError, "Must be at least 8 characters")
        XCTAssertTrue(validator.isValid("CorrectHorse1"))
    }

    // MARK: - Validator

    func testValidatorCollectsAllErrorsInRuleOrder() {
        let validator = Validator<String>(rules: [.required(), .email()])
        XCTAssertEqual(validator.validate("").errors.count, 2)
        XCTAssertTrue(validator.validate("grace@example.com").isValid)
        XCTAssertEqual(validator.validate("grace@example.com").errors, [])
    }

    func testCustomRule() {
        let adult = ValidationRule<Int>(message: "You must be 18 or older") { $0 >= 18 }
        XCTAssertFalse(adult.isSatisfied(by: 17))
        XCTAssertTrue(adult.isSatisfied(by: 18))
    }

    // MARK: - Comparable / equality

    func testComparableRules() {
        XCTAssertTrue(ValidationRule<Int>.atLeast(18, message: "m").isSatisfied(by: 18))
        XCTAssertFalse(ValidationRule<Int>.atLeast(18, message: "m").isSatisfied(by: 17))
        XCTAssertTrue(ValidationRule<Int>.atMost(120, message: "m").isSatisfied(by: 120))
        XCTAssertFalse(ValidationRule<Int>.atMost(120, message: "m").isSatisfied(by: 121))

        let range = ValidationRule<Int>.inRange(1...5, message: "m")
        XCTAssertTrue(range.isSatisfied(by: 1))
        XCTAssertTrue(range.isSatisfied(by: 5))
        XCTAssertFalse(range.isSatisfied(by: 6))
    }

    func testEqualsRuleForConfirmPassword() {
        let rule = ValidationRule<String>.equals("s3cret", message: "Passwords do not match")
        XCTAssertTrue(rule.isSatisfied(by: "s3cret"))
        XCTAssertEqual(rule.error(for: "s3creT"), "Passwords do not match")
    }

    // MARK: - FormField

    func testFieldHidesErrorsUntilTouched() {
        var field = FormField(
            value: "",
            validator: Validator<String>(rules: [.required(), .email()])
        )
        XCTAssertFalse(field.isValid)               // known from the start…
        XCTAssertEqual(field.errors.count, 2)
        XCTAssertEqual(field.visibleErrors, [])     // …but not shown yet
        XCTAssertNil(field.visibleError)

        field.markTouched()
        XCTAssertEqual(field.visibleErrors.count, 2)
        XCTAssertEqual(field.visibleError, "This field is required")
    }

    func testTouchedFieldErrorsUpdateLiveAsValueChanges() {
        var field = FormField(
            value: "not-an-email",
            validator: Validator<String>(rules: [.email()])
        )
        field.markTouched()
        XCTAssertEqual(field.visibleErrors, ["Enter a valid email address"])

        field.value = "grace@example.com"
        XCTAssertTrue(field.isValid)
        XCTAssertEqual(field.visibleErrors, [])
    }

    func testValidateMarksTouchedAndReportsValidity() {
        var field = FormField(
            value: "grace@example.com",
            validator: Validator<String>(rules: [.email()])
        )
        XCTAssertTrue(field.validate())
        XCTAssertTrue(field.isTouched)

        field.value = "nope"
        XCTAssertFalse(field.validate())
        XCTAssertEqual(field.visibleError, "Enter a valid email address")
    }
}
