import XCTest
@testable import SwiftModularKit

final class ToolCallStreamTests: XCTestCase {

    private func chunk(_ delta: String, finish: String = "null") -> String {
        #"{"choices":[{"delta":\#(delta),"finish_reason":\#(finish)}]}"#
    }

    func testSingleCallAccumulatesAcrossFragments() {
        var accumulator = ToolCallStreamAccumulator()
        accumulator.ingest(chunkJSON: chunk(
            #"{"role":"assistant","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"get_weather","arguments":""}}]}"#
        ))
        accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":0,"function":{"arguments":"{\"ci"}}]}"#
        ))
        let touched = accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":0,"function":{"arguments":"ty\":\"Tehran\"}"}}]}"#,
            finish: #""tool_calls""#
        ))

        XCTAssertEqual(touched.count, 1)
        let call = accumulator.calls[0]
        XCTAssertEqual(call.id, "call_1")
        XCTAssertEqual(call.name, "get_weather")
        XCTAssertEqual(call.arguments, #"{"city":"Tehran"}"#)
        XCTAssertEqual(call.argumentsState, .valid)
        XCTAssertTrue(accumulator.isFinishedForToolCalls)

        struct Args: Decodable { let city: String }
        XCTAssertEqual(call.decodeArguments(Args.self)?.city, "Tehran")
    }

    func testParallelCallsInterleaveByIndex() {
        var accumulator = ToolCallStreamAccumulator()
        accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":1,"id":"call_b","function":{"name":"b","arguments":"{"}},{"index":0,"id":"call_a","function":{"name":"a","arguments":"{"}}]}"#
        ))
        accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":0,"function":{"arguments":"}"}},{"index":1,"function":{"arguments":"}"}}]}"#
        ))
        XCTAssertEqual(accumulator.calls.map(\.id), ["call_a", "call_b"])
        XCTAssertEqual(accumulator.calls.map(\.arguments), ["{}", "{}"])
    }

    func testSplitFunctionNameIsAppended() {
        var accumulator = ToolCallStreamAccumulator()
        accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"get_","arguments":""}}]}"#
        ))
        accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":0,"function":{"name":"weather","arguments":"{}"}}]}"#
        ))
        XCTAssertEqual(accumulator.calls[0].name, "get_weather")
    }

    func testContentChunksAndDoneSentinelAreIgnored() {
        var accumulator = ToolCallStreamAccumulator()
        XCTAssertTrue(accumulator.ingest(chunkJSON: chunk(#"{"content":"hi"}"#)).isEmpty)
        XCTAssertTrue(accumulator.ingest(ServerSentEvent(data: "[DONE]")).isEmpty)
        XCTAssertTrue(accumulator.ingest(chunkJSON: "not json").isEmpty)
        XCTAssertTrue(accumulator.calls.isEmpty)
        XCTAssertNil(accumulator.finishReason)
    }

    func testPartialArgumentsDoNotDecodeYet() {
        var accumulator = ToolCallStreamAccumulator()
        accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"f","arguments":"{\"n\":4"}}]}"#
        ))
        struct Args: Decodable { let n: Int }
        XCTAssertEqual(accumulator.calls[0].argumentsState, .incomplete)
        XCTAssertNil(accumulator.calls[0].decodeArguments(Args.self))
    }

    func testResetClearsCallsAndFinishReason() {
        var accumulator = ToolCallStreamAccumulator()
        accumulator.ingest(chunkJSON: chunk(
            #"{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"f","arguments":"{}"}}]}"#,
            finish: #""tool_calls""#
        ))
        accumulator.reset()
        XCTAssertTrue(accumulator.calls.isEmpty)
        XCTAssertNil(accumulator.finishReason)
    }

    func testPartialJSONStates() {
        XCTAssertEqual(partialJSONState(of: ""), .empty)
        XCTAssertEqual(partialJSONState(of: "  \n"), .empty)
        XCTAssertEqual(partialJSONState(of: #"{"a":1}"#), .valid)
        XCTAssertEqual(partialJSONState(of: #"{"a":"x}y"}"#), .valid)
        XCTAssertEqual(partialJSONState(of: #"{"a":"x\"y"}"#), .valid)
        XCTAssertEqual(partialJSONState(of: "42"), .valid)
        XCTAssertEqual(partialJSONState(of: "true"), .valid)

        XCTAssertEqual(partialJSONState(of: "{"), .incomplete)
        XCTAssertEqual(partialJSONState(of: #"{"a":"#), .incomplete)
        XCTAssertEqual(partialJSONState(of: #"{"a":"Teh"#), .incomplete)
        XCTAssertEqual(partialJSONState(of: #"{"a":"x\"#), .incomplete)
        XCTAssertEqual(partialJSONState(of: "[1,2"), .incomplete)
        XCTAssertEqual(partialJSONState(of: "tru"), .incomplete)
        XCTAssertEqual(partialJSONState(of: "-"), .incomplete)

        XCTAssertEqual(partialJSONState(of: #"{"a":}"#), .invalid)
        XCTAssertEqual(partialJSONState(of: "[}]"), .invalid)
        XCTAssertEqual(partialJSONState(of: "{}x"), .invalid)
        XCTAssertEqual(partialJSONState(of: "{} {}"), .invalid)
        XCTAssertEqual(partialJSONState(of: "}"), .invalid)
    }
}
