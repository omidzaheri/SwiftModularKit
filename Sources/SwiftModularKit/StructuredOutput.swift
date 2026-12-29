import Foundation

/// A parsed JSON value with exact type identity — `true` is never the
/// number `1`, and `1.0` stays distinguishable from `"1"`. That matters
/// when the JSON came from an LLM: `JSONSerialization` bridges booleans
/// and numbers into the same `NSNumber`, so a schema check built on it
/// can wave through exactly the type confusion you asked the model not
/// to produce.
public enum JSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// JSON Schema-style type name: `"null"`, `"boolean"`, `"number"`,
    /// `"string"`, `"array"`, `"object"`.
    public var typeName: String {
        switch self {
        case .null: return "null"
        case .bool: return "boolean"
        case .number: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// `value["user"]?["name"]` without unwrapping dictionaries by hand.
    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    public subscript(index: Int) -> JSONValue? {
        guard let array = arrayValue, array.indices.contains(index) else { return nil }
        return array[index]
    }
}

/// Why a piece of text is not JSON, and where (character offset) it
/// stopped making sense — enough to log, show in a debug HUD, or feed
/// back to the model in a repair prompt.
public struct JSONParseError: Error, Sendable, Equatable {
    public let offset: Int
    public let message: String

    public init(offset: Int, message: String) {
        self.offset = offset
        self.message = message
    }
}

extension JSONValue {
    /// Strict JSON parsing: no trailing commas, no comments, no
    /// single quotes, no leading zeros. Duplicate object keys keep the
    /// last value, matching every mainstream parser. Nesting deeper
    /// than 100 levels is rejected instead of overflowing the stack
    /// on hostile or runaway model output.
    public static func parse(_ text: String) throws -> JSONValue {
        var parser = JSONParser(text: text)
        return try parser.parseDocument()
    }
}

private struct JSONParser {
    private let characters: [Character]
    private var index = 0
    private static let maxDepth = 100

    init(text: String) {
        characters = Array(text)
    }

    mutating func parseDocument() throws -> JSONValue {
        skipWhitespace()
        let value = try parseValue(depth: 0)
        skipWhitespace()
        guard index == characters.count else {
            throw error("unexpected trailing characters")
        }
        return value
    }

    private func error(_ message: String) -> JSONParseError {
        JSONParseError(offset: index, message: message)
    }

    private mutating func skipWhitespace() {
        while index < characters.count,
              characters[index] == " " || characters[index] == "\t"
                || characters[index] == "\n" || characters[index] == "\r" {
            index += 1
        }
    }

    private mutating func parseValue(depth: Int) throws -> JSONValue {
        guard depth <= Self.maxDepth else { throw error("nesting deeper than \(Self.maxDepth)") }
        guard index < characters.count else { throw error("unexpected end of input") }
        switch characters[index] {
        case "{": return try parseObject(depth: depth)
        case "[": return try parseArray(depth: depth)
        case "\"": return .string(try parseString())
        case "t": try consume(literal: "true"); return .bool(true)
        case "f": try consume(literal: "false"); return .bool(false)
        case "n": try consume(literal: "null"); return .null
        case "-", "0"..."9": return .number(try parseNumber())
        default: throw error("unexpected character '\(characters[index])'")
        }
    }

    private mutating func consume(literal: String) throws {
        for expected in literal {
            guard index < characters.count, characters[index] == expected else {
                throw error("expected '\(literal)'")
            }
            index += 1
        }
    }

    private mutating func parseObject(depth: Int) throws -> JSONValue {
        index += 1 // {
        var object: [String: JSONValue] = [:]
        skipWhitespace()
        if consumeIf("}") { return .object(object) }
        while true {
            skipWhitespace()
            guard index < characters.count, characters[index] == "\"" else {
                throw error("expected string key")
            }
            let key = try parseString()
            skipWhitespace()
            guard consumeIf(":") else { throw error("expected ':' after key") }
            skipWhitespace()
            object[key] = try parseValue(depth: depth + 1)
            skipWhitespace()
            if consumeIf("}") { return .object(object) }
            guard consumeIf(",") else { throw error("expected ',' or '}'") }
        }
    }

    private mutating func parseArray(depth: Int) throws -> JSONValue {
        index += 1 // [
        var array: [JSONValue] = []
        skipWhitespace()
        if consumeIf("]") { return .array(array) }
        while true {
            skipWhitespace()
            array.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            if consumeIf("]") { return .array(array) }
            guard consumeIf(",") else { throw error("expected ',' or ']'") }
        }
    }

    private mutating func consumeIf(_ character: Character) -> Bool {
        guard index < characters.count, characters[index] == character else { return false }
        index += 1
        return true
    }

    private mutating func parseString() throws -> String {
        index += 1 // opening quote
        var result = ""
        while index < characters.count {
            let character = characters[index]
            index += 1
            switch character {
            case "\"":
                return result
            case "\\":
                guard index < characters.count else { throw error("unterminated escape") }
                let escape = characters[index]
                index += 1
                switch escape {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "/": result.append("/")
                case "b": result.append("\u{08}")
                case "f": result.append("\u{0C}")
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                case "u": result.append(try parseUnicodeEscape())
                default: throw error("invalid escape '\\\(escape)'")
                }
            default:
                guard character.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) else {
                    throw error("unescaped control character in string")
                }
                result.append(character)
            }
        }
        throw error("unterminated string")
    }

    private mutating func parseUnicodeEscape() throws -> Character {
        let first = try parseHexQuad()
        if (0xD800...0xDBFF).contains(first) {
            // High surrogate: a low surrogate must follow as \uXXXX.
            guard index + 1 < characters.count,
                  characters[index] == "\\", characters[index + 1] == "u" else {
                throw error("unpaired high surrogate")
            }
            index += 2
            let second = try parseHexQuad()
            guard (0xDC00...0xDFFF).contains(second) else {
                throw error("expected low surrogate")
            }
            let value = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
            guard let scalar = Unicode.Scalar(UInt32(value)) else {
                throw error("invalid unicode escape")
            }
            return Character(scalar)
        }
        guard !(0xDC00...0xDFFF).contains(first),
              let scalar = Unicode.Scalar(UInt32(first)) else {
            throw error("invalid unicode escape")
        }
        return Character(scalar)
    }

    private mutating func parseHexQuad() throws -> Int {
        var value = 0
        for _ in 0..<4 {
            guard index < characters.count, let digit = characters[index].hexDigitValue else {
                throw error("expected 4 hex digits after \\u")
            }
            value = value * 16 + digit
            index += 1
        }
        return value
    }

    private mutating func parseNumber() throws -> Double {
        let start = index
        _ = consumeIf("-")
        guard index < characters.count, characters[index].isNumber else {
            throw error("expected digit")
        }
        if characters[index] == "0" {
            index += 1
        } else {
            while index < characters.count, characters[index].isNumber { index += 1 }
        }
        if index < characters.count, characters[index] == "." {
            index += 1
            guard index < characters.count, characters[index].isNumber else {
                throw error("expected digit after decimal point")
            }
            while index < characters.count, characters[index].isNumber { index += 1 }
        }
        if index < characters.count, characters[index] == "e" || characters[index] == "E" {
            index += 1
            if index < characters.count, characters[index] == "+" || characters[index] == "-" {
                index += 1
            }
            guard index < characters.count, characters[index].isNumber else {
                throw error("expected digit in exponent")
            }
            while index < characters.count, characters[index].isNumber { index += 1 }
        }
        let text = String(characters[start..<index])
        guard let value = Double(text), value.isFinite else {
            throw error("number out of range")
        }
        return value
    }
}

/// Pulls the JSON out of what models actually return: a fenced
/// ```` ```json ```` block, or prose wrapped around one object/array
/// ("Here is the result: {...} Hope that helps!"). Balanced scanning
/// respects strings and escapes, so a `"}"` inside a value does not
/// end the object early.
public enum JSONExtractor {
    /// The extracted JSON text, or `nil` when the reply contains no
    /// fenced block and no `{`/`[` at all. Extraction is not parsing:
    /// feed the result to `JSONValue.parse` (or a validator) to find
    /// out whether it is actually valid.
    public static func extract(from text: String) -> String? {
        if let fenced = extractFenced(from: text) { return fenced }
        return extractBalanced(from: text)
    }

    private static func extractFenced(from text: String) -> String? {
        guard let fenceStart = text.range(of: "```") else { return nil }
        let afterFence = text[fenceStart.upperBound...]
        // Skip the language tag ("json") up to the end of its line.
        guard let lineEnd = afterFence.firstIndex(of: "\n") else { return nil }
        let body = afterFence[afterFence.index(after: lineEnd)...]
        guard let fenceEnd = body.range(of: "```") else { return nil }
        let candidate = body[..<fenceEnd.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return candidate.isEmpty ? nil : candidate
    }

    private static func extractBalanced(from text: String) -> String? {
        let characters = Array(text)
        guard let start = characters.firstIndex(where: { $0 == "{" || $0 == "[" }) else {
            return nil
        }
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < characters.count {
            let character = characters[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else {
                switch character {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 {
                        return String(characters[start...index])
                    }
                default: break
                }
            }
            index += 1
        }
        // Unbalanced (truncated stream): hand back the tail so the
        // parser can report where it ran out.
        return String(characters[start...])
    }
}

/// A small, typed subset of JSON Schema — the part structured-output
/// prompts actually use. Schemas are values: compose them, store them
/// next to the prompt, unit-test them without a model in the loop.
public indirect enum JSONSchema: Sendable, Equatable {
    case any
    case null
    case boolean
    case string(minLength: Int? = nil, maxLength: Int? = nil, pattern: String? = nil)
    case number(minimum: Double? = nil, maximum: Double? = nil)
    /// A number with no fractional part (`3` and `3.0` pass, `3.5` does not).
    case integer(minimum: Double? = nil, maximum: Double? = nil)
    case array(items: JSONSchema, minCount: Int? = nil, maxCount: Int? = nil)
    case object(properties: [String: JSONSchema],
                required: Set<String> = [],
                additionalProperties: Bool = true)
    /// One of an exact set of values (the usual case: string enums).
    case enumeration([JSONValue])
    /// `null`, or a value matching the wrapped schema.
    case nullable(JSONSchema)

    public static func oneOf(_ values: [String]) -> JSONSchema {
        .enumeration(values.map(JSONValue.string))
    }
}

/// One way a value broke the schema. `path` is JSONPath-flavoured
/// (`$.user.tags[2]`), so an issue list can go straight into a repair
/// prompt: "Fix these problems and return only JSON: …".
public struct ValidationIssue: Sendable, Equatable {
    public let path: String
    public let message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }
}

/// The outcome of validating one model reply: the parsed value when
/// there was JSON to parse, and *every* issue found — not just the
/// first — so one repair round-trip can fix them all.
public struct StructuredOutputResult: Sendable, Equatable {
    public let value: JSONValue?
    public let issues: [ValidationIssue]

    public var isValid: Bool { value != nil && issues.isEmpty }

    /// Prompt-ready summary, one issue per line.
    public var repairPrompt: String {
        issues.map { "- \($0.path): \($0.message)" }.joined(separator: "\n")
    }
}

/// Schema-checks LLM structured output on-device, before it reaches
/// your models. Extraction (fences/prose) and strict parsing are
/// built in; type confusion (`"42"` for a number, `true` for `1`) is
/// reported, never coerced away silently.
public struct StructuredOutputValidator: Sendable, Equatable {
    public let schema: JSONSchema

    public init(schema: JSONSchema) {
        self.schema = schema
    }

    /// Validate a raw model reply: extract, parse, then check.
    public func validate(reply: String) -> StructuredOutputResult {
        guard let extracted = JSONExtractor.extract(from: reply) else {
            return StructuredOutputResult(
                value: nil,
                issues: [ValidationIssue(path: "$", message: "no JSON found in reply")])
        }
        do {
            let value = try JSONValue.parse(extracted)
            return StructuredOutputResult(value: value, issues: validate(value))
        } catch let parseError as JSONParseError {
            return StructuredOutputResult(
                value: nil,
                issues: [ValidationIssue(
                    path: "$",
                    message: "invalid JSON at offset \(parseError.offset): \(parseError.message)")])
        } catch {
            return StructuredOutputResult(
                value: nil,
                issues: [ValidationIssue(path: "$", message: "invalid JSON")])
        }
    }

    /// Validate an already-parsed value. Issues are reported in a
    /// deterministic order (sorted keys), so results are diffable in
    /// tests and logs.
    public func validate(_ value: JSONValue) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        check(value, against: schema, path: "$", issues: &issues)
        return issues
    }

    private func check(_ value: JSONValue,
                       against schema: JSONSchema,
                       path: String,
                       issues: inout [ValidationIssue]) {
        func issue(_ message: String) {
            issues.append(ValidationIssue(path: path, message: message))
        }

        switch schema {
        case .any:
            return

        case .null:
            if value != .null { issue("expected null, got \(value.typeName)") }

        case .boolean:
            if value.boolValue == nil { issue("expected boolean, got \(value.typeName)") }

        case .string(let minLength, let maxLength, let pattern):
            guard let string = value.stringValue else {
                issue("expected string, got \(value.typeName)")
                return
            }
            if let minLength, string.count < minLength {
                issue("string length \(string.count) is below minimum \(minLength)")
            }
            if let maxLength, string.count > maxLength {
                issue("string length \(string.count) exceeds maximum \(maxLength)")
            }
            if let pattern {
                guard let regex = try? NSRegularExpression(pattern: pattern) else {
                    issue("invalid pattern in schema: \(pattern)")
                    return
                }
                let range = NSRange(string.startIndex..., in: string)
                if regex.firstMatch(in: string, range: range) == nil {
                    issue("string does not match pattern \(pattern)")
                }
            }

        case .number(let minimum, let maximum):
            guard let number = value.numberValue else {
                issue("expected number, got \(value.typeName)")
                return
            }
            checkRange(number, minimum: minimum, maximum: maximum, issue: issue)

        case .integer(let minimum, let maximum):
            guard let number = value.numberValue else {
                issue("expected integer, got \(value.typeName)")
                return
            }
            if number != number.rounded() {
                issue("expected integer, got \(number)")
            }
            checkRange(number, minimum: minimum, maximum: maximum, issue: issue)

        case .array(let items, let minCount, let maxCount):
            guard let array = value.arrayValue else {
                issue("expected array, got \(value.typeName)")
                return
            }
            if let minCount, array.count < minCount {
                issue("array count \(array.count) is below minimum \(minCount)")
            }
            if let maxCount, array.count > maxCount {
                issue("array count \(array.count) exceeds maximum \(maxCount)")
            }
            for (index, element) in array.enumerated() {
                check(element, against: items, path: "\(path)[\(index)]", issues: &issues)
            }

        case .object(let properties, let required, let additionalProperties):
            guard let object = value.objectValue else {
                issue("expected object, got \(value.typeName)")
                return
            }
            for key in required.sorted() where object[key] == nil {
                issues.append(ValidationIssue(
                    path: "\(path).\(key)", message: "missing required property"))
            }
            for key in object.keys.sorted() {
                if let propertySchema = properties[key] {
                    check(object[key]!, against: propertySchema,
                          path: "\(path).\(key)", issues: &issues)
                } else if !additionalProperties {
                    issues.append(ValidationIssue(
                        path: "\(path).\(key)", message: "unexpected additional property"))
                }
            }

        case .enumeration(let allowed):
            if !allowed.contains(value) {
                let options = allowed.map(describe).joined(separator: ", ")
                issue("expected one of [\(options)], got \(describe(value))")
            }

        case .nullable(let wrapped):
            if value != .null {
                check(value, against: wrapped, path: path, issues: &issues)
            }
        }
    }

    private func checkRange(_ number: Double,
                            minimum: Double?,
                            maximum: Double?,
                            issue: (String) -> Void) {
        if let minimum, number < minimum {
            issue("value \(number) is below minimum \(minimum)")
        }
        if let maximum, number > maximum {
            issue("value \(number) exceeds maximum \(maximum)")
        }
    }

    private func describe(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let bool): return "\(bool)"
        case .number(let number): return "\(number)"
        case .string(let string): return "\"\(string)\""
        case .array, .object: return value.typeName
        }
    }
}
