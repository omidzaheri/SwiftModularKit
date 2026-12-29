import XCTest
@testable import SwiftModularKit

final class StructuredOutputTests: XCTestCase {

    private let recipeSchema = JSONSchema.object(
        properties: [
            "title": .string(minLength: 1, maxLength: 80),
            "servings": .integer(minimum: 1, maximum: 24),
            "difficulty": .oneOf(["easy", "medium", "hard"]),
            "tags": .array(items: .string(), maxCount: 5),
            "rating": .nullable(.number(minimum: 0, maximum: 5)),
        ],
        required: ["title", "servings", "difficulty"],
        additionalProperties: false)

    func testValidReplyPasses() {
        let validator = StructuredOutputValidator(schema: recipeSchema)
        let result = validator.validate(reply: """
            {"title": "Soup", "servings": 4, "difficulty": "easy",
             "tags": ["warm"], "rating": null}
            """)
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.value?["title"]?.stringValue, "Soup")
        XCTAssertEqual(result.value?["servings"]?.numberValue, 4)
    }

    func testExtractsFencedJSON() {
        let reply = """
            Here you go:

            ```json
            {"title": "Soup", "servings": 4, "difficulty": "easy"}
            ```

            Let me know if you want variations!
            """
        XCTAssertEqual(JSONExtractor.extract(from: reply),
                       #"{"title": "Soup", "servings": 4, "difficulty": "easy"}"#)
        XCTAssertTrue(StructuredOutputValidator(schema: recipeSchema)
            .validate(reply: reply).isValid)
    }

    func testExtractsJSONFromProseRespectingStrings() {
        // The "}" inside the string must not end the object early.
        let reply = #"Sure! {"title": "a } b", "servings": 2, "difficulty": "hard"} done"#
        let result = StructuredOutputValidator(schema: recipeSchema).validate(reply: reply)
        XCTAssertTrue(result.isValid)
        XCTAssertEqual(result.value?["title"]?.stringValue, "a } b")
    }

    func testReportsEveryIssueWithPaths() {
        let validator = StructuredOutputValidator(schema: recipeSchema)
        let result = validator.validate(reply: """
            {"title": "", "servings": 99, "difficulty": "impossible",
             "tags": ["ok", 7], "surprise": true}
            """)
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.issues.map(\.path),
                       ["$.difficulty", "$.servings", "$.surprise", "$.tags[1]", "$.title"])
        XCTAssertTrue(result.repairPrompt.contains("$.difficulty"))
    }

    func testMissingRequiredProperty() {
        let result = StructuredOutputValidator(schema: recipeSchema)
            .validate(reply: #"{"title": "Soup"}"#)
        XCTAssertEqual(result.issues.map(\.path), ["$.difficulty", "$.servings"])
        XCTAssertTrue(result.issues.allSatisfy { $0.message.contains("missing") })
    }

    func testTypeConfusionIsNotCoerced() {
        let validator = StructuredOutputValidator(schema: .object(
            properties: ["count": .integer(), "flag": .boolean],
            required: ["count", "flag"]))
        // "42" is not a number, and 1 is not a boolean.
        let result = validator.validate(reply: #"{"count": "42", "flag": 1}"#)
        XCTAssertEqual(result.issues.map(\.path), ["$.count", "$.flag"])
        XCTAssertTrue(validator.validate(reply: #"{"count": 42, "flag": true}"#).isValid)
    }

    func testIntegerRejectsFractionButAcceptsWholeDouble() {
        let validator = StructuredOutputValidator(schema: .integer())
        XCTAssertTrue(validator.validate(.number(3.0)).isEmpty)
        XCTAssertEqual(validator.validate(.number(3.5)).count, 1)
    }

    func testStringPatternAndLength() {
        let validator = StructuredOutputValidator(
            schema: .string(minLength: 3, pattern: "^[a-z]+$"))
        XCTAssertTrue(validator.validate(.string("abc")).isEmpty)
        XCTAssertEqual(validator.validate(.string("AB")).count, 2)
    }

    func testNoJSONAndBrokenJSONAreIssuesNotCrashes() {
        let validator = StructuredOutputValidator(schema: recipeSchema)
        let prose = validator.validate(reply: "I cannot help with that.")
        XCTAssertNil(prose.value)
        XCTAssertEqual(prose.issues.first?.message, "no JSON found in reply")

        let truncated = validator.validate(reply: #"{"title": "Soup", "serv"#)
        XCTAssertNil(truncated.value)
        XCTAssertTrue(truncated.issues.first?.message.contains("invalid JSON") == true)
    }

    func testParserHandlesEscapesAndSurrogatePairs() throws {
        let value = try JSONValue.parse(#"{"emoji": "\uD83D\uDE00", "line": "a\nb", "n": -1.5e2}"#)
        XCTAssertEqual(value["emoji"]?.stringValue, "😀")
        XCTAssertEqual(value["line"]?.stringValue, "a\nb")
        XCTAssertEqual(value["n"]?.numberValue, -150)
    }

    func testParserIsStrict() {
        for broken in [#"{"a": 1,}"#, "{'a': 1}", #"{"a": 01}"#, "[1, 2", "tru", ""] {
            XCTAssertThrowsError(try JSONValue.parse(broken), "should reject: \(broken)")
        }
        XCTAssertThrowsError(try JSONValue.parse(String(repeating: "[", count: 150)))
    }

    func testNestedArrayPaths() {
        let validator = StructuredOutputValidator(
            schema: .array(items: .object(
                properties: ["id": .integer()], required: ["id"])))
        let result = validator.validate(reply: #"[{"id": 1}, {"id": "x"}, {}]"#)
        XCTAssertEqual(result.issues.map(\.path), ["$[1].id", "$[2].id"])
    }
}
