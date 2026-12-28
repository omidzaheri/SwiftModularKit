import XCTest
@testable import SwiftModularKit

final class ServerSentEventsTests: XCTestCase {
    func testSimpleDataEventDefaultsToMessage() {
        let events = SSEParser.parse("data: hello\n\n")
        XCTAssertEqual(events, [ServerSentEvent(data: "hello")])
    }

    func testEventTypeAndIDAreCarried() {
        let events = SSEParser.parse("id: 42\nevent: token\ndata: hi\n\n")
        XCTAssertEqual(events.first?.id, "42")
        XCTAssertEqual(events.first?.event, "token")
    }

    func testIDCarriesForwardUntilReplaced() {
        let events = SSEParser.parse("id: 1\ndata: a\n\ndata: b\n\nid: 2\ndata: c\n\n")
        XCTAssertEqual(events.map(\.id), ["1", "1", "2"])
    }

    func testMultiLineDataJoinsWithNewline() {
        let events = SSEParser.parse("data: line one\ndata: line two\n\n")
        XCTAssertEqual(events.first?.data, "line one\nline two")
    }

    func testOnlyOneLeadingSpaceIsStripped() {
        let events = SSEParser.parse("data:  indented\ndata:flush\n\n")
        XCTAssertEqual(events.first?.data, " indented\nflush")
    }

    func testCommentsAndHeartbeatsAreIgnored() {
        let events = SSEParser.parse(": ping\n\ndata: real\n\n: ping\n\n")
        XCTAssertEqual(events.map(\.data), ["real"])
    }

    func testEventWithoutDataIsNeverDispatched() {
        XCTAssertTrue(SSEParser.parse("event: token\n\nretry: 3000\n\n\n").isEmpty)
    }

    func testRetryAcceptsDigitsOnly() {
        XCTAssertEqual(SSEParser.parse("retry: 2500\ndata: x\n\n").first?.retryMilliseconds, 2500)
        XCTAssertNil(SSEParser.parse("retry: soon\ndata: x\n\n").first?.retryMilliseconds)
    }

    func testUnknownFieldsAreIgnored() {
        let events = SSEParser.parse("foo: bar\ndata: kept\n\n")
        XCTAssertEqual(events.map(\.data), ["kept"])
    }

    func testCRLFAndCROnlyLineEndings() {
        XCTAssertEqual(SSEParser.parse("data: a\r\n\r\ndata: b\r\r").map(\.data), ["a", "b"])
    }

    func testChunkBoundariesAnywhere() {
        var parser = SSEParser()
        var events: [ServerSentEvent] = []
        // Split mid-field, mid-value, and between the two blank-line LFs.
        for chunk in ["da", "ta: hel", "lo\n", "\n", "data: wor", "ld\n\n"] {
            events += parser.feed(chunk)
        }
        XCTAssertEqual(events.map(\.data), ["hello", "world"])
    }

    func testCRLFSplitAcrossChunksIsOneLineEnding() {
        var parser = SSEParser()
        var events = parser.feed("data: a\r")
        events += parser.feed("\n\r")
        events += parser.feed("\n")
        XCTAssertEqual(events.map(\.data), ["a"])
    }

    func testLeadingBOMIsDropped() {
        XCTAssertEqual(SSEParser.parse("\u{FEFF}data: x\n\n").map(\.data), ["x"])
    }

    func testFinishFlushesUnterminatedFinalEvent() {
        var parser = SSEParser()
        XCTAssertTrue(parser.feed("data: last").isEmpty)
        XCTAssertEqual(parser.finish().map(\.data), ["last"])
    }

    func testDataFeedDecodesUTF8() {
        var parser = SSEParser()
        let events = parser.feed(Data("data: سلام\n\n".utf8))
        XCTAssertEqual(events.first?.data, "سلام")
    }

    func testDoneSentinel() {
        let events = SSEParser.parse("data: [DONE]\n\n")
        XCTAssertTrue(events.first?.isDoneSentinel ?? false)
        XCTAssertNil(events.first?.chatTokenDelta)
    }

    func testChatTokenDeltaExtractsOpenAIContent() {
        let body = """
        data: {"choices":[{"delta":{"role":"assistant"}}]}

        data: {"choices":[{"delta":{"content":"Hel"}}]}

        data: {"choices":[{"delta":{"content":"lo"}}]}

        data: [DONE]

        """
        let tokens = SSEParser.parse(body).compactMap(\.chatTokenDelta)
        XCTAssertEqual(tokens.joined(), "Hello")
    }

    func testDecodeReturnsNilForMismatchedPayload() {
        struct Payload: Decodable { let count: Int }
        XCTAssertEqual(SSEParser.parse("data: {\"count\":3}\n\n").first?.decode(Payload.self)?.count, 3)
        XCTAssertNil(SSEParser.parse("data: not json\n\n").first?.decode(Payload.self))
    }

    func testLastEventIdForReconnect() {
        var parser = SSEParser()
        _ = parser.feed("id: 99\ndata: x\n\n")
        XCTAssertEqual(parser.lastEventId, "99")
    }
}
