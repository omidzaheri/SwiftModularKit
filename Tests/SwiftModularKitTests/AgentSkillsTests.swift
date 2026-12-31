import XCTest
@testable import SwiftModularKit

final class AgentSkillsTests: XCTestCase {

    private func skill(_ name: String, _ description: String,
                       triggers: [String] = [],
                       body: String = "Do the thing carefully.") -> AgentSkill {
        AgentSkill(name: name, description: description,
                   triggers: triggers, body: body)
    }

    func testParseFrontmatterInlineAndBlockLists() throws {
        let parsed = try AgentSkill.parse(markdown: """
        ---
        name: code-review
        description: "Review a pull request for bugs"
        triggers: [review this PR, check my diff]
        allowed-tools:
          - read_file
          - search_code
        license: MIT
        ---
        # Code review
        Look for correctness first.
        """)
        XCTAssertEqual(parsed.name, "code-review")
        XCTAssertEqual(parsed.description, "Review a pull request for bugs")
        XCTAssertEqual(parsed.triggers, ["review this PR", "check my diff"])
        XCTAssertEqual(parsed.allowedTools, ["read_file", "search_code"])
        XCTAssertTrue(parsed.body.hasPrefix("# Code review"))
    }

    func testParseRejectsMissingAndUnterminatedFrontmatter() {
        XCTAssertThrowsError(try AgentSkill.parse(markdown: "# Just a body")) {
            XCTAssertEqual($0 as? AgentSkillError, .missingFrontmatter)
        }
        XCTAssertThrowsError(try AgentSkill.parse(
            markdown: "---\nname: x\ndescription: y\nbody without a fence")) {
            XCTAssertEqual($0 as? AgentSkillError, .unterminatedFrontmatter)
        }
        XCTAssertThrowsError(try AgentSkill.parse(
            markdown: "---\ndescription: no name\n---\nBody")) {
            XCTAssertEqual($0 as? AgentSkillError, .missingField("name"))
        }
    }

    func testParseRejectsNonSlugNameAndEmptyBody() {
        XCTAssertThrowsError(try AgentSkill.parse(
            markdown: "---\nname: Code Review\ndescription: d\n---\nBody"))
        XCTAssertThrowsError(try AgentSkill.parse(
            markdown: "---\nname: ok-name\ndescription: d\n---\n  \n"))
    }

    func testRegisterReplacesSameNameAndRejectsInvalid() throws {
        var registry = SkillRegistry()
        XCTAssertNil(try registry.register(skill("a-skill", "first")))
        let replaced = try registry.register(skill("a-skill", "second"))
        XCTAssertEqual(replaced?.description, "first")
        XCTAssertEqual(registry.count, 1)
        XCTAssertEqual(registry.skill(named: "a-skill")?.description, "second")
        XCTAssertThrowsError(try registry.register(skill("Bad Name", "x")))
        XCTAssertNotNil(registry.remove(named: "a-skill"))
        XCTAssertEqual(registry.count, 0)
    }

    func testCatalogIsCheapTierWithoutBodies() throws {
        var registry = SkillRegistry()
        try registry.register(skill("code-review", "Review pull requests",
                                    body: "SECRET BODY TEXT"))
        try registry.register(skill("release-notes", "Write release notes"))
        let catalog = registry.catalogBlock()
        XCTAssertTrue(catalog.contains("- code-review: Review pull requests"))
        XCTAssertTrue(catalog.contains("- release-notes: Write release notes"))
        XCTAssertFalse(catalog.contains("SECRET BODY TEXT"))
    }

    func testCatalogRespectsCharacterCapWholeLinesOnly() throws {
        var registry = SkillRegistry()
        try registry.register(skill("a-skill", String(repeating: "a", count: 40)))
        try registry.register(skill("b-skill", String(repeating: "b", count: 40)))
        let catalog = registry.catalogBlock(maxCharacters: 80)
        XCTAssertLessThanOrEqual(catalog.count, 80)
        XCTAssertTrue(catalog.contains("a-skill"))
        XCTAssertFalse(catalog.contains("b-skill"))
    }

    func testTriggerPhraseBeatsWordOverlap() throws {
        var registry = SkillRegistry()
        try registry.register(skill(
            "generic-writing", "Write and review text, documents and notes"))
        try registry.register(skill(
            "code-review", "Review code",
            triggers: ["review this PR"]))
        let matches = registry.select(for: "please review this PR for me")
        XCTAssertEqual(matches.first?.skill.name, "code-review")
        XCTAssertEqual(matches.first?.matchedTriggers, ["review this PR"])
    }

    func testSelectIgnoresStopwordsAndUnrelatedSkills() throws {
        var registry = SkillRegistry()
        try registry.register(skill("cooking", "Recipes and meal planning"))
        XCTAssertTrue(registry.select(for: "what is the weather").isEmpty)
        XCTAssertEqual(registry.promptBlock(for: "what is the weather"), "")
    }

    func testSelectIsDeterministicOnTies() throws {
        var registry = SkillRegistry()
        try registry.register(skill("zeta", "swift testing help"))
        try registry.register(skill("alpha", "swift testing help"))
        let names = registry.select(for: "swift testing").map(\.skill.name)
        XCTAssertEqual(names, ["alpha", "zeta"])
    }

    func testSelectRespectsMaxSkillsAndBudgetWholeSkillsOnly() throws {
        var registry = SkillRegistry()
        let bigBody = String(repeating: "x", count: 500)
        try registry.register(skill("big", "swift concurrency",
                                    triggers: ["swift concurrency"],
                                    body: bigBody))
        try registry.register(skill("small", "swift concurrency tips",
                                    body: "Short."))
        // Budget fits the small skill but not the big one's body:
        // big is skipped whole, small still loads.
        let matches = registry.select(for: "swift concurrency",
                                      maxSkills: 3, maxCharacters: 200)
        XCTAssertEqual(matches.map(\.skill.name), ["small"])
        let capped = registry.select(for: "swift concurrency",
                                     maxSkills: 1, maxCharacters: 10_000)
        XCTAssertEqual(capped.count, 1)
        XCTAssertEqual(capped.first?.skill.name, "big")
    }

    func testPromptBlockRendersSelectedBodies() throws {
        var registry = SkillRegistry()
        try registry.register(skill("code-review", "Review pull requests",
                                    body: "Check correctness first."))
        let block = registry.promptBlock(for: "review pull requests please")
        XCTAssertTrue(block.hasPrefix("## Skill: code-review"))
        XCTAssertTrue(block.contains("Check correctness first."))
    }

    func testDuplicateTriggersDeduplicatedCaseInsensitively() {
        let parsed = skill("a-skill", "d",
                           triggers: ["Review", "review", "  ", "Ship it"])
        XCTAssertEqual(parsed.triggers, ["Review", "Ship it"])
    }

    func testRegistryCodableRoundTrip() throws {
        var registry = SkillRegistry()
        try registry.register(skill("code-review", "Review pull requests",
                                    triggers: ["review this PR"]))
        let data = try JSONEncoder().encode(registry)
        let restored = try JSONDecoder().decode(SkillRegistry.self, from: data)
        XCTAssertEqual(restored, registry)
        XCTAssertEqual(restored.select(for: "review this PR").count, 1)
    }
}
