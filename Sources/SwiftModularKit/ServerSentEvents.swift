import Foundation

/// One dispatched server-sent event (`text/event-stream`).
///
/// `event` defaults to `"message"` when the stream sends no `event:`
/// field, exactly as the SSE specification requires. Multi-line
/// `data:` fields arrive already joined with `\n`.
public struct ServerSentEvent: Sendable, Equatable {
    /// Last `id:` value seen, carried forward across events until the
    /// stream sets a new one. Send it back as `Last-Event-ID` on
    /// reconnect so the server can resume instead of replaying.
    public let id: String?
    /// Event type, e.g. `"message"`, `"token"`, `"error"`.
    public let event: String
    /// Payload with multi-line `data:` fields joined by `\n`.
    public let data: String
    /// Reconnection delay from a `retry:` field, in milliseconds.
    public let retryMilliseconds: Int?

    public init(
        id: String? = nil,
        event: String = "message",
        data: String,
        retryMilliseconds: Int? = nil
    ) {
        self.id = id
        self.event = event
        self.data = data
        self.retryMilliseconds = retryMilliseconds
    }

    /// The `[DONE]` sentinel OpenAI-compatible streaming APIs send as
    /// the final event. It is not JSON — check this before decoding.
    public var isDoneSentinel: Bool {
        data.trimmingCharacters(in: .whitespaces) == "[DONE]"
    }

    /// Decode `data` as JSON. Returns `nil` for the `[DONE]` sentinel
    /// and for payloads that do not match `type`, instead of throwing
    /// mid-stream and losing every token that follows.
    public func decode<T: Decodable>(_ type: T.Type) -> T? {
        guard !isDoneSentinel, let bytes = data.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: bytes)
    }

    /// The text delta of an OpenAI-compatible chat-completion chunk
    /// (`choices[0].delta.content`), or `nil` for role-only first
    /// chunks, finish chunks, the `[DONE]` sentinel, and any payload
    /// that is not a chat chunk. Append non-`nil` values in order to
    /// rebuild the streamed reply.
    public var chatTokenDelta: String? {
        decode(ChatChunk.self)?.choices.first?.delta.content
    }

    private struct ChatChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta
        }
        let choices: [Choice]
    }
}

/// Incremental parser for `text/event-stream` — the wire format every
/// LLM token stream, live feed, and progress endpoint speaks.
///
/// Network chunks never align with event boundaries: a chunk can end
/// mid-line, mid-UTF-8-sequence is handled by feeding `Data`, and one
/// chunk can hold five events. Feed whatever arrives, get back the
/// events that completed:
///
/// ```swift
/// var parser = SSEParser()
/// for try await chunk in responseBytes {          // URLSession bytes
///     for event in parser.feed(chunk) {
///         if let token = event.chatTokenDelta { reply += token }
///         if event.isDoneSentinel { break }
///     }
/// }
/// ```
///
/// The parser follows the SSE specification where it matters in
/// practice: `:` comment lines (heartbeats) are ignored, one leading
/// space after the colon is stripped, `id:` values containing a NUL
/// are rejected, `retry:` only accepts digits, CR / LF / CRLF all end
/// a line, and a leading byte-order mark is dropped. An event with no
/// `data:` is never dispatched, so a stray blank line or a lone
/// `retry:` cannot surface as an empty message.
public struct SSEParser: Sendable {
    private var lineBuffer = ""
    private var dataLines: [String] = []
    private var pendingEventType: String?
    private var pendingRetry: Int?
    private var lastEventID: String?
    private var sawFirstCharacter = false
    /// A trailing CR might be half of a CRLF split across chunks;
    /// hold the line until the next character disambiguates.
    private var pendingCarriageReturn = false

    public init() {}

    /// The most recent event ID, for a `Last-Event-ID` reconnect header.
    public var lastEventId: String? { lastEventID }

    /// Feed one network chunk; returns every event it completed.
    public mutating func feed(_ chunk: String) -> [ServerSentEvent] {
        var events: [ServerSentEvent] = []
        // Iterate scalars, not Characters: Swift treats "\r\n" as one
        // grapheme cluster, which would hide both line endings.
        for scalar in chunk.unicodeScalars {
            if !sawFirstCharacter {
                sawFirstCharacter = true
                if scalar == "\u{FEFF}" { continue }  // BOM
            }
            if pendingCarriageReturn {
                pendingCarriageReturn = false
                if let event = finishLine() { events.append(event) }
                if scalar == "\n" { continue }  // second half of CRLF
            }
            switch scalar {
            case "\r":
                pendingCarriageReturn = true
            case "\n":
                if let event = finishLine() { events.append(event) }
            default:
                lineBuffer.unicodeScalars.append(scalar)
            }
        }
        return events
    }

    /// Feed raw bytes. Invalid UTF-8 is replaced, never traps: a
    /// stream is untrusted input, and one bad byte must not kill it.
    public mutating func feed(_ chunk: Data) -> [ServerSentEvent] {
        feed(String(decoding: chunk, as: UTF8.self))
    }

    /// Flush at end of stream. A final event that arrived without its
    /// terminating blank line is dispatched if it has data; an
    /// unterminated partial line is treated as a complete line.
    public mutating func finish() -> [ServerSentEvent] {
        var events: [ServerSentEvent] = []
        if pendingCarriageReturn {
            pendingCarriageReturn = false
            if let event = finishLine() { events.append(event) }
        }
        if !lineBuffer.isEmpty {
            if let event = finishLine() { events.append(event) }
        }
        if let event = dispatch() { events.append(event) }
        return events
    }

    /// Parse a complete stream body in one call (tests, fixtures,
    /// non-streaming fallbacks).
    public static func parse(_ body: String) -> [ServerSentEvent] {
        var parser = SSEParser()
        return parser.feed(body) + parser.finish()
    }

    // MARK: - Line handling

    private mutating func finishLine() -> ServerSentEvent? {
        let line = lineBuffer
        lineBuffer = ""
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil }  // comment / heartbeat

        let field: String
        var value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
        } else {
            field = line
            value = ""
        }

        switch field {
        case "data":
            dataLines.append(value)
        case "event":
            pendingEventType = value
        case "id":
            // Per spec, an id containing NUL is ignored entirely.
            if !value.contains("\0") { lastEventID = value }
        case "retry":
            if !value.isEmpty, value.allSatisfy(\.isNumber) {
                pendingRetry = Int(value)
            }
        default:
            break  // unknown fields are ignored, per spec
        }
        return nil
    }

    private mutating func dispatch() -> ServerSentEvent? {
        defer {
            dataLines = []
            pendingEventType = nil
            pendingRetry = nil
        }
        guard !dataLines.isEmpty else { return nil }
        return ServerSentEvent(
            id: lastEventID,
            event: pendingEventType ?? "message",
            data: dataLines.joined(separator: "\n"),
            retryMilliseconds: pendingRetry
        )
    }
}
