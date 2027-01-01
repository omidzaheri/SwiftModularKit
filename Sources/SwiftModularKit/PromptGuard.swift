import Foundation

/// Redacts secrets and PII from text before it leaves the device —
/// the guardrail step every "paste anything into the chat" AI
/// feature needs and most skip. Users paste API keys, JWTs, card
/// numbers and private keys into prompts, support chats and logs;
/// `PromptGuard` finds them on-device and replaces them before the
/// text reaches an LLM provider, an analytics pipeline, or a log
/// file.
///
/// This is pattern-based defence in depth, not a guarantee: it
/// catches the shapes credentials actually take (provider key
/// prefixes, `Bearer …`, JWTs, PEM blocks, `password = …`
/// assignments, credentials embedded in URLs) plus emails and
/// Luhn-valid card numbers, so order numbers and dates are not
/// redacted by mistake. Pair it with `StructuredLogger` (which
/// redacts by metadata key) for the values you already know are
/// sensitive.
///
/// ```swift
/// let guardrail = PromptGuard()
/// let result = guardrail.redact(userMessage)
/// sendToModel(result.text)               // secrets already gone
/// if !result.isClean {
///     showBanner("We removed \(result.findings.count) sensitive item(s).")
/// }
/// ```
public struct PromptGuard: Sendable {

    /// How a matched secret is replaced.
    public enum Replacement: Sendable, Equatable {
        /// `[REDACTED:api-key]` — tells the model (and the user)
        /// what kind of thing was removed, leaks nothing.
        case placeholder
        /// `••••4242` — keeps the last four characters so a user
        /// can recognise *which* card/key it was. Never use for
        /// short secrets; matches under 8 characters are fully
        /// masked.
        case maskedKeepingLast4
    }

    /// One detection rule: a regular expression plus the name
    /// reported in findings and placeholders.
    public struct Rule: Sendable, Equatable {
        public let id: String
        public let pattern: String
        /// Higher wins when two rules match overlapping text
        /// (a JWT inside `Bearer …` is one finding, not two).
        public let priority: Int
        /// Capture group to redact instead of the whole match —
        /// `password = hunter2hunter` keeps the label, loses
        /// only the value. `0` means the whole match.
        public let captureGroup: Int
        /// Internal: only accept matches whose digits pass the
        /// Luhn checksum (card numbers).
        let requiresLuhn: Bool

        public init(id: String, pattern: String, priority: Int = 0,
                    captureGroup: Int = 0) {
            self.id = id
            self.pattern = pattern
            self.priority = priority
            self.captureGroup = captureGroup
            self.requiresLuhn = false
        }

        init(id: String, pattern: String, priority: Int = 0,
             captureGroup: Int = 0, requiresLuhn: Bool) {
            self.id = id
            self.pattern = pattern
            self.priority = priority
            self.captureGroup = captureGroup
            self.requiresLuhn = requiresLuhn
        }

        /// `false` when the pattern does not compile; such rules
        /// are skipped during scans instead of crashing the app
        /// over a typo in a custom rule.
        public var isValid: Bool {
            (try? NSRegularExpression(pattern: pattern)) != nil
        }
    }

    /// One sensitive span found in the original text. Offsets are
    /// `Character` offsets into that text, so they stay correct
    /// after emoji and other multi-unit characters. The matched
    /// value itself is deliberately not stored — a findings list
    /// must be safe to log.
    public struct Finding: Sendable, Equatable, Codable {
        public let ruleID: String
        public let start: Int
        public let end: Int
        public var length: Int { end - start }
    }

    public struct Result: Sendable, Equatable {
        /// The text with every finding replaced.
        public let text: String
        public let findings: [Finding]
        public var isClean: Bool { findings.isEmpty }
        /// Findings per rule id, for banners and metrics.
        public var countsByRule: [String: Int] {
            Dictionary(grouping: findings, by: \.ruleID)
                .mapValues(\.count)
        }
    }

    public let rules: [Rule]
    public let replacement: Replacement

    public init(rules: [Rule] = Rule.defaults,
                replacement: Replacement = .placeholder) {
        self.rules = rules
        self.replacement = replacement
    }

    // MARK: - Scanning

    /// All sensitive spans in `text`, in order, non-overlapping.
    /// When rules overlap, the higher-priority (then longer)
    /// match wins and the rest are dropped.
    public func scan(_ text: String) -> [Finding] {
        resolvedMatches(in: text).map(\.finding)
    }

    public func containsSensitive(_ text: String) -> Bool {
        !scan(text).isEmpty
    }

    /// Replaces every finding and reports what was removed.
    public func redact(_ text: String) -> Result {
        let matches = resolvedMatches(in: text)
        guard !matches.isEmpty else {
            return Result(text: text, findings: [])
        }
        var output = ""
        var cursor = text.startIndex
        for match in matches {
            output += text[cursor..<match.range.lowerBound]
            output += replacementText(for: match)
            cursor = match.range.upperBound
        }
        output += text[cursor...]
        return Result(text: output, findings: matches.map(\.finding))
    }

    // MARK: - Internals

    private struct Match {
        let finding: Finding
        let range: Range<String.Index>
        let value: String
        let priority: Int
    }

    private func resolvedMatches(in text: String) -> [Match] {
        var candidates: [Match] = []
        let fullRange = NSRange(text.startIndex..., in: text)
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern)
            else { continue }
            for hit in regex.matches(in: text, range: fullRange) {
                let group = min(rule.captureGroup, hit.numberOfRanges - 1)
                let nsRange = hit.range(at: group)
                guard nsRange.location != NSNotFound,
                      let range = Range(nsRange, in: text) else { continue }
                let value = String(text[range])
                if rule.requiresLuhn && !Self.isLuhnValidCard(value) {
                    continue
                }
                candidates.append(Match(
                    finding: Finding(
                        ruleID: rule.id,
                        start: text.distance(from: text.startIndex,
                                             to: range.lowerBound),
                        end: text.distance(from: text.startIndex,
                                           to: range.upperBound)),
                    range: range, value: value, priority: rule.priority))
            }
        }
        // Highest priority first, longest first on ties, then
        // earliest — deterministic regardless of rule order.
        let ranked = candidates.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            if $0.finding.length != $1.finding.length {
                return $0.finding.length > $1.finding.length
            }
            return $0.finding.start < $1.finding.start
        }
        var accepted: [Match] = []
        for candidate in ranked
        where !accepted.contains(where: { $0.range.overlaps(candidate.range) }) {
            accepted.append(candidate)
        }
        return accepted.sorted { $0.finding.start < $1.finding.start }
    }

    private func replacementText(for match: Match) -> String {
        switch replacement {
        case .placeholder:
            return "[REDACTED:\(match.finding.ruleID)]"
        case .maskedKeepingLast4:
            let compact = match.value.filter { !$0.isWhitespace && $0 != "-" }
            guard compact.count >= 8 else { return "••••" }
            return "••••" + String(compact.suffix(4))
        }
    }

    /// 13–19 digits passing the Luhn checksum — the check that
    /// keeps order numbers, dates and phone numbers unredacted.
    static func isLuhnValidCard(_ value: String) -> Bool {
        let digits = value.compactMap { $0.wholeNumberValue }
        guard digits.count == value.filter(\.isNumber).count,
              (13...19).contains(digits.count) else { return false }
        var sum = 0
        for (index, digit) in digits.reversed().enumerated() {
            if index % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }
}

extension PromptGuard.Rule {
    /// The built-in rule set, most specific first. Priorities make
    /// a private-key block beat anything inside it, and a labelled
    /// assignment (`api_key = …`) beat the bare key it contains.
    public static let defaults: [PromptGuard.Rule] = [
        .init(id: "private-key",
              pattern: #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
              priority: 100),
        .init(id: "credential-assignment",
              pattern: #"(?i)\b(?:api[_-]?key|secret|password|passwd|access[_-]?token|auth[_-]?token)\s*[:=]\s*["']?([^\s"']{8,})"#,
              priority: 90, captureGroup: 1),
        .init(id: "url-password",
              pattern: #"\b[a-z][a-z0-9+.-]*://[^\s/@:]+:([^\s/@]{4,})@"#,
              priority: 85, captureGroup: 1),
        .init(id: "bearer-token",
              pattern: #"(?i)\bBearer\s+([A-Za-z0-9._~+/=-]{16,})"#,
              priority: 80, captureGroup: 1),
        .init(id: "api-key",
              pattern: #"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}\b"#,
              priority: 70),
        .init(id: "api-key",
              pattern: #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"#,
              priority: 70),
        .init(id: "api-key",
              pattern: #"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#,
              priority: 70),
        .init(id: "api-key",
              pattern: #"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#,
              priority: 70),
        .init(id: "api-key",
              pattern: #"\bAIza[A-Za-z0-9_-]{35}\b"#,
              priority: 70),
        .init(id: "api-key",
              pattern: #"\bxox[baprs]-[A-Za-z0-9-]{10,}\b"#,
              priority: 70),
        .init(id: "jwt",
              pattern: #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#,
              priority: 60),
        .init(id: "credit-card",
              pattern: #"\b(?:\d[ -]?){12,18}\d\b"#,
              priority: 50, requiresLuhn: true),
        .init(id: "email",
              pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#,
              priority: 10),
    ]
}
