import Foundation

/// Whether the JSON text accumulated so far can already be used,
/// is still on its way, or will never become valid JSON.
public enum PartialJSONState: Sendable, Equatable {
    /// Nothing but whitespace has arrived yet.
    case empty
    /// A prefix of some valid JSON document — more fragments can
    /// still complete it (unclosed string, bracket, or escape).
    case incomplete
    /// Complete, parseable JSON.
    case valid
    /// No suffix can repair this text (mismatched closer, trailing
    /// garbage after a complete value, bad escape, …).
    case invalid
}

/// Classify possibly-partial JSON, e.g. the `arguments` string of a
/// streamed LLM tool call, which arrives a few characters at a time.
///
/// This is a prefix check, not a full parser: `.incomplete` means
/// "keep waiting", `.valid` means `JSONSerialization` accepts it,
/// and `.invalid` means waiting will not help — surface the error
/// instead of hanging until the stream ends.
public func partialJSONState(of text: String) -> PartialJSONState {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return .empty }

    var stack: [Character] = []
    var inString = false
    var escaped = false
    // A top-level value already closed (`{}`, `"x"`): anything but
    // whitespace after it is trailing garbage.
    var closedTopLevelValue = false
    // A bare scalar (`42`, `true`) is being read at the top level.
    var readingScalar = false

    for character in trimmed {
        if inString {
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                inString = false
                if stack.isEmpty { closedTopLevelValue = true }
            }
            continue
        }
        switch character {
        case "\"", "{", "[":
            if closedTopLevelValue || (stack.isEmpty && readingScalar) {
                return .invalid
            }
            if character == "\"" {
                inString = true
            } else {
                stack.append(character)
            }
        case "}", "]":
            let opener: Character = character == "}" ? "{" : "["
            guard stack.last == opener else { return .invalid }
            stack.removeLast()
            if stack.isEmpty { closedTopLevelValue = true }
        default:
            if character.isWhitespace {
                if stack.isEmpty && readingScalar { closedTopLevelValue = true }
            } else {
                if closedTopLevelValue { return .invalid }
                if stack.isEmpty { readingScalar = true }
            }
        }
    }

    if inString || escaped || !stack.isEmpty {
        return .incomplete
    }
    // Structurally closed: only a real parse can tell `{"a":}` or
    // `tru` apart from valid JSON. A bare fragment that is a prefix
    // of a literal (`tru`, `nul`, `-`, `1e`) is still incomplete.
    // Wrapped in an array so bare fragments (`42`, `true`) parse
    // on every platform, not only where fragments are allowed.
    if (try? JSONSerialization.jsonObject(
        with: Data("[\(trimmed)]".utf8)
    )) != nil {
        return .valid
    }
    let literals = ["true", "false", "null"]
    if literals.contains(where: { $0.hasPrefix(trimmed) && $0 != trimmed }) {
        return .incomplete
    }
    if trimmed.last.map({ "-+.eE".contains($0) }) == true,
       Double(trimmed.dropLast()) != nil || trimmed == "-" {
        return .incomplete
    }
    return .invalid
}

/// One tool call rebuilt from streamed fragments.
public struct AccumulatedToolCall: Sendable, Equatable, Identifiable {
    /// Position in the model's `tool_calls` array. Parallel calls
    /// interleave fragments; this is how they are told apart.
    public let index: Int
    /// Provider call id (`call_…`), sent in the first fragment only.
    public internal(set) var id: String?
    /// Function name, also usually complete in the first fragment,
    /// but appended like everything else in case it is split.
    public internal(set) var name: String
    /// The raw `arguments` JSON text accumulated so far. Partial
    /// until `argumentsState == .valid`.
    public internal(set) var arguments: String

    public var argumentsState: PartialJSONState {
        partialJSONState(of: arguments)
    }

    /// Decode the accumulated arguments once they are complete JSON.
    /// Returns `nil` while they are partial or do not match `type`,
    /// so callers can retry on the next fragment instead of throwing
    /// mid-stream.
    public func decodeArguments<T: Decodable>(_ type: T.Type) -> T? {
        guard argumentsState == .valid,
              let bytes = arguments.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: bytes)
    }
}

/// Rebuilds LLM tool calls from an OpenAI-compatible chat stream.
///
/// Tool calls do not arrive whole: the first chunk carries the call
/// `id` and function `name`, later chunks carry a few characters of
/// the `arguments` JSON each, and parallel calls interleave by
/// `index`. Feed every `ServerSentEvent` to `ingest(_:)`; it returns
/// the calls touched by that event so the UI can show progress
/// (name + partial arguments) before the stream finishes.
///
/// ```swift
/// var accumulator = ToolCallStreamAccumulator()
/// for event in parser.feed(chunk) {
///     for call in accumulator.ingest(event) where call.argumentsState == .valid {
///         run(call)   // arguments are complete JSON now
///     }
/// }
/// ```
public struct ToolCallStreamAccumulator: Sendable {
    private var callsByIndex: [Int: AccumulatedToolCall] = [:]
    /// `finish_reason` of the stream (`"tool_calls"`, `"stop"`, …),
    /// once a chunk carries one.
    public private(set) var finishReason: String?

    public init() {}

    /// All calls seen so far, ordered by `index`.
    public var calls: [AccumulatedToolCall] {
        callsByIndex.values.sorted { $0.index < $1.index }
    }

    /// True once the stream announced it finished for tool calls.
    public var isFinishedForToolCalls: Bool {
        finishReason == "tool_calls"
    }

    /// Ingest one SSE event. Non-chat payloads, role/content-only
    /// chunks, and the `[DONE]` sentinel are ignored. Returns the
    /// calls this event created or extended, ordered by `index`.
    @discardableResult
    public mutating func ingest(_ event: ServerSentEvent) -> [AccumulatedToolCall] {
        guard let chunk = event.decode(ChatChunk.self) else { return [] }
        return ingest(chunk)
    }

    /// Ingest one raw chunk payload (the JSON after `data:`).
    @discardableResult
    public mutating func ingest(chunkJSON: String) -> [AccumulatedToolCall] {
        ingest(ServerSentEvent(data: chunkJSON))
    }

    private mutating func ingest(_ chunk: ChatChunk) -> [AccumulatedToolCall] {
        var touched: [Int] = []
        for choice in chunk.choices {
            if let reason = choice.finishReason {
                finishReason = reason
            }
            for fragment in choice.delta.toolCalls ?? [] {
                var call = callsByIndex[fragment.index] ?? AccumulatedToolCall(
                    index: fragment.index, id: nil, name: "", arguments: ""
                )
                if let id = fragment.id, !id.isEmpty {
                    call.id = id
                }
                if let name = fragment.function?.name {
                    call.name += name
                }
                if let arguments = fragment.function?.arguments {
                    call.arguments += arguments
                }
                callsByIndex[fragment.index] = call
                if !touched.contains(fragment.index) {
                    touched.append(fragment.index)
                }
            }
        }
        return touched.sorted().compactMap { callsByIndex[$0] }
    }

    /// Forget all accumulated calls, e.g. before the next reply.
    public mutating func reset() {
        callsByIndex = [:]
        finishReason = nil
    }

    private struct ChatChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct ToolCallFragment: Decodable {
                    struct FunctionFragment: Decodable {
                        let name: String?
                        let arguments: String?
                    }
                    let index: Int
                    let id: String?
                    let function: FunctionFragment?
                }
                let toolCalls: [ToolCallFragment]?

                enum CodingKeys: String, CodingKey {
                    case toolCalls = "tool_calls"
                }
            }
            let delta: Delta
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }
        }
        let choices: [Choice]
    }
}
