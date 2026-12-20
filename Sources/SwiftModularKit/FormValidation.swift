import Foundation

/// One check a form value must pass, with the message to show when it
/// does not.
///
/// Rules are values, so a screen declares its validation next to the
/// field it belongs to and reuses the same rule everywhere the same
/// constraint applies:
///
/// ```swift
/// let email = Validator<String>(rules: [.required(), .email()])
/// let result = email.validate(text)
/// if !result.isValid { show(result.firstError) }
/// ```
///
/// The built-in rules cover the common form constraints; anything
/// else is one initializer away:
///
/// ```swift
/// let adult = ValidationRule<Int>(message: "You must be 18 or older") { $0 >= 18 }
/// ```
public struct ValidationRule<Value: Sendable>: Sendable {
    /// Shown to the user when the value fails this rule.
    public let message: String
    private let check: @Sendable (Value) -> Bool

    public init(message: String, check: @escaping @Sendable (Value) -> Bool) {
        self.message = message
        self.check = check
    }

    /// Whether `value` passes this rule.
    public func isSatisfied(by value: Value) -> Bool {
        check(value)
    }

    /// The failure message for `value`, or `nil` when it passes.
    public func error(for value: Value) -> String? {
        isSatisfied(by: value) ? nil : message
    }
}

/// The outcome of running a ``Validator`` over one value.
public struct ValidationResult: Sendable, Equatable {
    /// Every failure message, in rule order. Empty when valid.
    public let errors: [String]

    public init(errors: [String]) {
        self.errors = errors
    }

    public var isValid: Bool { errors.isEmpty }

    /// The first failure — what most forms show under the field.
    public var firstError: String? { errors.first }
}

/// An ordered set of rules for one field.
///
/// Validation collects *all* failures rather than stopping at the
/// first, so a password field can say "too short" and "needs a
/// number" in one pass instead of making the user fix one, resubmit,
/// and discover the next.
public struct Validator<Value: Sendable>: Sendable {
    public let rules: [ValidationRule<Value>]

    public init(rules: [ValidationRule<Value>]) {
        self.rules = rules
    }

    public init(_ rules: ValidationRule<Value>...) {
        self.rules = rules
    }

    public func validate(_ value: Value) -> ValidationResult {
        ValidationResult(errors: rules.compactMap { $0.error(for: value) })
    }

    public func isValid(_ value: Value) -> Bool {
        rules.allSatisfy { $0.isSatisfied(by: value) }
    }
}

// MARK: - String rules

extension ValidationRule where Value == String {
    /// Non-empty once surrounding whitespace is trimmed, so `"   "`
    /// does not count as a name.
    public static func required(
        message: String = "This field is required"
    ) -> ValidationRule<String> {
        ValidationRule(message: message) {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// At least `count` characters, counted as written (spaces
    /// included — they are legitimate password characters). Pair
    /// with ``required(message:)`` when blank input should fail too.
    public static func minLength(
        _ count: Int,
        message: String? = nil
    ) -> ValidationRule<String> {
        ValidationRule(message: message ?? "Must be at least \(count) characters") {
            $0.count >= count
        }
    }

    /// At most `count` characters, counted as written.
    public static func maxLength(
        _ count: Int,
        message: String? = nil
    ) -> ValidationRule<String> {
        ValidationRule(message: message ?? "Must be at most \(count) characters") {
            $0.count <= count
        }
    }

    /// A pragmatic email shape check: one `@`, a non-empty local
    /// part, and a dotted domain with a real-looking TLD. This
    /// catches typos at the form; it does not try to be the full
    /// RFC grammar — only sending mail proves an address exists.
    public static func email(
        message: String = "Enter a valid email address"
    ) -> ValidationRule<String> {
        ValidationRule(message: message) { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.contains(where: \.isWhitespace) else { return false }
            let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty else { return false }
            let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
            guard labels.count >= 2, labels.last!.count >= 2 else { return false }
            return labels.allSatisfy { label in
                !label.isEmpty
                    && !label.hasPrefix("-")
                    && !label.hasSuffix("-")
                    && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }
        }
    }

    /// The whole value matches `pattern` (anchored — a partial
    /// match does not pass). An invalid pattern fails closed:
    /// every value is rejected rather than silently accepted.
    public static func matches(
        pattern: String,
        message: String
    ) -> ValidationRule<String> {
        let regex = try? NSRegularExpression(pattern: "^(?:\(pattern))$")
        return ValidationRule(message: message) { value in
            guard let regex else { return false }
            let range = NSRange(value.startIndex..., in: value)
            return regex.firstMatch(in: value, range: range) != nil
        }
    }

    public static func containsUppercase(
        message: String = "Must contain an uppercase letter"
    ) -> ValidationRule<String> {
        ValidationRule(message: message) { $0.contains(where: \.isUppercase) }
    }

    public static func containsLowercase(
        message: String = "Must contain a lowercase letter"
    ) -> ValidationRule<String> {
        ValidationRule(message: message) { $0.contains(where: \.isLowercase) }
    }

    public static func containsDigit(
        message: String = "Must contain a number"
    ) -> ValidationRule<String> {
        ValidationRule(message: message) { $0.contains(where: \.isNumber) }
    }
}

extension Validator where Value == String {
    /// The usual password policy as one validator: minimum length
    /// plus an uppercase letter, a lowercase letter, and a number.
    /// All unmet requirements are reported together.
    public static func password(minLength: Int = 8) -> Validator<String> {
        Validator(rules: [
            .minLength(minLength),
            .containsUppercase(),
            .containsLowercase(),
            .containsDigit(),
        ])
    }
}

// MARK: - Comparable and equality rules

extension ValidationRule where Value: Comparable {
    public static func atLeast(
        _ minimum: Value,
        message: String
    ) -> ValidationRule<Value> {
        ValidationRule(message: message) { $0 >= minimum }
    }

    public static func atMost(
        _ maximum: Value,
        message: String
    ) -> ValidationRule<Value> {
        ValidationRule(message: message) { $0 <= maximum }
    }

    public static func inRange(
        _ range: ClosedRange<Value>,
        message: String
    ) -> ValidationRule<Value> {
        ValidationRule(message: message) { range.contains($0) }
    }
}

extension ValidationRule where Value: Equatable {
    /// The value equals `other` — the confirm-password check. The
    /// expected value is captured when the rule is built, so build
    /// it at submit time (or rebuild it as the other field changes)
    /// rather than once when the form appears.
    public static func equals(
        _ other: Value,
        message: String
    ) -> ValidationRule<Value> {
        ValidationRule(message: message) { $0 == other }
    }
}

// MARK: - Form field

/// A form field's value, its validator, and whether the user has
/// interacted enough for errors to be shown.
///
/// The rule every good form follows: do not shout "required" at a
/// field the user has not reached yet. Errors exist from the start
/// (``errors``, ``isValid`` — use them to enable the submit button),
/// but ``visibleErrors`` stays empty until ``markTouched()`` is
/// called, typically when the field loses focus or the form is
/// submitted. Once touched, errors update live as the value changes.
public struct FormField<Value: Sendable>: Sendable {
    public var value: Value
    public let validator: Validator<Value>
    /// Whether errors may be shown yet. See ``markTouched()``.
    public private(set) var isTouched = false

    public init(value: Value, validator: Validator<Value>) {
        self.value = value
        self.validator = validator
    }

    /// Every current failure, touched or not.
    public var errors: [String] { validator.validate(value).errors }

    public var isValid: Bool { validator.isValid(value) }

    /// Failures to render under the field: none until touched.
    public var visibleErrors: [String] { isTouched ? errors : [] }

    /// The first visible failure, for the common one-line caption.
    public var visibleError: String? { visibleErrors.first }

    /// Allow errors to show — call on blur, or for every field when
    /// the user submits.
    public mutating func markTouched() {
        isTouched = true
    }

    /// Mark touched and report validity: the submit-time check.
    @discardableResult
    public mutating func validate() -> Bool {
        markTouched()
        return isValid
    }
}
