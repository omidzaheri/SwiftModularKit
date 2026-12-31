import Foundation

/// One reusable instruction pack for an agent — the `SKILL.md` idea
/// behind the agent-skills wave (small, composable skills an agent
/// loads on demand instead of one giant system prompt), brought
/// on-device for Swift apps.
///
/// A skill is deliberately two-tier: `name` + `description` are the
/// cheap catalog entry a model can always see, `body` is the full
/// instructions loaded only when the skill is selected. That split
/// is the whole point — twenty skills in the catalog cost a few
/// hundred characters; twenty bodies in every prompt do not.
public struct AgentSkill: Sendable, Equatable, Codable, Identifiable {
    public var id: String { name }
    /// Slug: lowercase letters, digits and hyphens (`code-review`).
    public let name: String
    /// One line saying when to use it. This is what selection reads.
    public let description: String
    /// Phrases that should pull this skill in (`"review this PR"`).
    public let triggers: [String]
    /// Tools the skill expects, for hosts that gate tool access.
    public let allowedTools: [String]
    /// The full instructions, loaded only on selection.
    public let body: String

    public init(name: String, description: String,
                triggers: [String] = [], allowedTools: [String] = [],
                body: String) {
        self.name = name.trimmingCharacters(in: .whitespaces)
        self.description = description.trimmingCharacters(in: .whitespaces)
        self.triggers = Self.deduplicated(triggers)
        self.allowedTools = Self.deduplicated(allowedTools)
        self.body = body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  seen.insert(trimmed.lowercased()).inserted else { return nil }
            return trimmed
        }
    }

    /// Why this skill cannot be registered, or `nil` if it can.
    public var validationProblem: String? {
        if name.isEmpty { return "name is empty" }
        let slug = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        if name.unicodeScalars.contains(where: { !slug.contains($0) })
            || name.hasPrefix("-") || name.hasSuffix("-") || name.contains("--") {
            return "name '\(name)' is not a slug (lowercase, digits, single hyphens)"
        }
        if description.isEmpty { return "description is empty" }
        if body.isEmpty { return "body is empty" }
        return nil
    }
}

public enum AgentSkillError: Error, Equatable, Sendable {
    case missingFrontmatter
    case unterminatedFrontmatter
    case missingField(String)
    case invalid(AgentSkillProblem)
}

public struct AgentSkillProblem: Equatable, Sendable {
    public let name: String
    public let problem: String
    public init(name: String, problem: String) {
        self.name = name
        self.problem = problem
    }
}

extension AgentSkill {
    /// Parses a `SKILL.md`-shaped document: `---` frontmatter with
    /// `name`, `description`, optional `triggers` / `allowed-tools`
    /// (inline `[a, b]` or `- item` lines), then the markdown body.
    /// This is a strict subset of YAML on purpose — a skill file is
    /// authored content, and silently misparsing it is worse than
    /// refusing it. Unknown frontmatter keys are ignored so files
    /// written for other agent hosts still load.
    public static func parse(markdown: String) throws -> AgentSkill {
        let lines = markdown.components(separatedBy: "\n")
        var index = 0
        while index < lines.count,
              lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
            index += 1
        }
        guard index < lines.count,
              lines[index].trimmingCharacters(in: .whitespaces) == "---" else {
            throw AgentSkillError.missingFrontmatter
        }
        index += 1

        var fields: [String: String] = [:]
        var lists: [String: [String]] = [:]
        var currentListKey: String?
        var closed = false
        while index < lines.count {
            let raw = lines[index]
            let line = raw.trimmingCharacters(in: .whitespaces)
            index += 1
            if line == "---" { closed = true; break }
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("- "), let key = currentListKey {
                lists[key, default: []].append(unquoted(String(line.dropFirst(2))))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon])
                .trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            if value.isEmpty {
                currentListKey = key
                lists[key] = lists[key] ?? []
            } else if value.hasPrefix("["), value.hasSuffix("]") {
                currentListKey = nil
                lists[key] = value.dropFirst().dropLast()
                    .split(separator: ",")
                    .map { unquoted(String($0)) }
                    .filter { !$0.isEmpty }
            } else {
                currentListKey = nil
                fields[key] = unquoted(value)
            }
        }
        guard closed else { throw AgentSkillError.unterminatedFrontmatter }
        guard let name = fields["name"], !name.isEmpty else {
            throw AgentSkillError.missingField("name")
        }
        guard let description = fields["description"], !description.isEmpty else {
            throw AgentSkillError.missingField("description")
        }
        let skill = AgentSkill(
            name: name,
            description: description,
            triggers: lists["triggers"] ?? [],
            allowedTools: lists["allowed-tools"] ?? lists["allowed_tools"] ?? [],
            body: lines[index...].joined(separator: "\n")
        )
        if let problem = skill.validationProblem {
            throw AgentSkillError.invalid(
                AgentSkillProblem(name: skill.name, problem: problem))
        }
        return skill
    }

    private static func unquoted(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2,
              (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
                || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))
        else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
    }
}

/// A selected skill plus *why* it was selected, so a debug screen
/// (or a log line) can answer "why did the agent load that?".
public struct SkillMatch: Sendable, Equatable {
    public let skill: AgentSkill
    public let score: Double
    /// Trigger phrases found verbatim in the request.
    public let matchedTriggers: [String]
    /// Meaningful request words also present in name/description.
    public let matchedWords: [String]
}

/// Registry + selection for `AgentSkill`s. Pure value type,
/// `Codable`, no I/O: load skill files however your app ships them
/// (bundle, download, user import), register them here, and per
/// request ask for the few that fit the context budget.
public struct SkillRegistry: Sendable, Equatable, Codable {
    private var skillsByName: [String: AgentSkill] = [:]

    public init() {}

    /// All registered skills, name order — deterministic output.
    public var skills: [AgentSkill] {
        skillsByName.values.sorted { $0.name < $1.name }
    }

    public var count: Int { skillsByName.count }

    public func skill(named name: String) -> AgentSkill? {
        skillsByName[name]
    }

    /// Registers a skill, replacing any skill with the same name
    /// (re-importing an updated file should win, not duplicate).
    /// Returns the replaced skill, if any. Invalid skills throw —
    /// a broken skill file must fail at import, not mid-conversation.
    @discardableResult
    public mutating func register(_ skill: AgentSkill) throws -> AgentSkill? {
        if let problem = skill.validationProblem {
            throw AgentSkillError.invalid(
                AgentSkillProblem(name: skill.name, problem: problem))
        }
        return skillsByName.updateValue(skill, forKey: skill.name)
    }

    @discardableResult
    public mutating func remove(named name: String) -> AgentSkill? {
        skillsByName.removeValue(forKey: name)
    }

    /// The cheap tier: one line per skill. Put this in the system
    /// prompt so the model knows what exists; bodies stay out
    /// until `select` pulls them in.
    public func catalogBlock(maxCharacters: Int = 2_000) -> String {
        var lines = ["Available skills:"]
        var used = lines[0].count
        for skill in skills {
            let line = "- \(skill.name): \(skill.description)"
            guard used + 1 + line.count <= maxCharacters else { break }
            lines.append(line)
            used += 1 + line.count
        }
        return lines.count > 1 ? lines.joined(separator: "\n") : ""
    }

    /// Ranks skills for a request and returns the best that fit.
    ///
    /// Scoring is explainable, not magic: a trigger phrase found
    /// verbatim is the strongest signal, then word overlap with
    /// name + description (stopwords ignored). Ties break by name,
    /// so the same request always selects the same skills — which
    /// also keeps prompt caching stable. Skills that would push
    /// the rendered block past `maxCharacters` are skipped whole;
    /// a half-loaded instruction pack is worse than none.
    public func select(for request: String,
                       maxSkills: Int = 3,
                       maxCharacters: Int = 6_000) -> [SkillMatch] {
        let lowered = request.lowercased()
        let requestWords = Self.words(in: request)
        guard !requestWords.isEmpty, maxSkills > 0 else { return [] }

        let ranked: [SkillMatch] = skills.compactMap { skill in
            let matchedTriggers = skill.triggers.filter {
                lowered.contains($0.lowercased())
            }
            let skillWords = Self.words(
                in: skill.name.replacingOccurrences(of: "-", with: " ")
                    + " " + skill.description)
            let matchedWords = requestWords.intersection(skillWords).sorted()
            let score = Double(matchedTriggers.count) * 10
                + Double(matchedWords.count)
            guard score > 0 else { return nil }
            return SkillMatch(skill: skill, score: score,
                              matchedTriggers: matchedTriggers,
                              matchedWords: matchedWords)
        }
        .sorted {
            $0.score != $1.score
                ? $0.score > $1.score
                : $0.skill.name < $1.skill.name
        }

        var selected: [SkillMatch] = []
        var used = 0
        for match in ranked where selected.count < maxSkills {
            let cost = Self.rendered(match.skill).count
                + (selected.isEmpty ? 0 : 2)  // "\n\n" separator
            guard used + cost <= maxCharacters else { continue }
            selected.append(match)
            used += cost
        }
        return selected
    }

    /// The expensive tier: full bodies of the selected skills,
    /// ready to append to a prompt. Empty when nothing matched —
    /// never an empty heading wasting tokens.
    public func promptBlock(for request: String,
                            maxSkills: Int = 3,
                            maxCharacters: Int = 6_000) -> String {
        select(for: request, maxSkills: maxSkills,
               maxCharacters: maxCharacters)
            .map { Self.rendered($0.skill) }
            .joined(separator: "\n\n")
    }

    private static func rendered(_ skill: AgentSkill) -> String {
        "## Skill: \(skill.name)\n\(skill.body)"
    }

    private static let stopwords: Set<String> = [
        "the", "a", "an", "and", "or", "to", "of", "for", "in", "on",
        "with", "this", "that", "it", "is", "are", "be", "please",
        "can", "you", "i", "me", "my", "we", "how", "what", "when",
    ]

    private static func words(in text: String) -> Set<String> {
        Set(text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count > 2 && !stopwords.contains($0) })
    }
}
