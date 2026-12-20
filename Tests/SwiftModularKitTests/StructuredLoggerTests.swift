import XCTest
@testable import SwiftModularKit

final class StructuredLoggerTests: XCTestCase {
    private let fixedDate = Date(timeIntervalSince1970: 1_766_000_000)

    private func makeLogger(
        minimumLevel: LogLevel = .trace,
        baseMetadata: [String: String] = [:]
    ) -> (StructuredLogger, InMemoryLogDestination) {
        let sink = InMemoryLogDestination()
        let logger = StructuredLogger(
            category: "network",
            minimumLevel: minimumLevel,
            baseMetadata: baseMetadata,
            destinations: [sink],
            now: { self.fixedDate }
        )
        return (logger, sink)
    }

    func testLevelsAreOrderedBySeverity() {
        XCTAssertLessThan(LogLevel.trace, .debug)
        XCTAssertLessThan(LogLevel.info, .warning)
        XCTAssertLessThan(LogLevel.error, .fault)
        XCTAssertEqual(LogLevel.allCases.count, 6)
    }

    func testRecordCapturesCategoryLevelMessageAndTime() {
        let (logger, sink) = makeLogger()
        logger.info("Loaded feed", metadata: ["count": "20"])

        XCTAssertEqual(sink.records.count, 1)
        let record = sink.records[0]
        XCTAssertEqual(record.level, .info)
        XCTAssertEqual(record.category, "network")
        XCTAssertEqual(record.message, "Loaded feed")
        XCTAssertEqual(record.metadata, ["count": "20"])
        XCTAssertEqual(record.timestamp, fixedDate)
        XCTAssertNotNil(record.source)
    }

    func testRecordsBelowMinimumLevelAreDropped() {
        let (logger, sink) = makeLogger(minimumLevel: .warning)
        logger.trace("t")
        logger.debug("d")
        logger.info("i")
        logger.warning("w")
        logger.error("e")

        XCTAssertEqual(sink.records.map(\.message), ["w", "e"])
        XCTAssertFalse(logger.isEnabled(.info))
        XCTAssertTrue(logger.isEnabled(.warning))
    }

    func testFilteredMessageIsNeverEvaluated() {
        let (logger, _) = makeLogger(minimumLevel: .error)
        var evaluated = false
        logger.debug({
            evaluated = true
            return "expensive"
        }())
        XCTAssertFalse(evaluated)
    }

    func testBaseMetadataMergesAndCallSiteWins() {
        let (logger, sink) = makeLogger(baseMetadata: ["app": "demo", "env": "prod"])
        logger.info("hello", metadata: ["env": "staging"])
        XCTAssertEqual(sink.records[0].metadata, ["app": "demo", "env": "staging"])
    }

    func testSensitiveMetadataValuesAreRedacted() {
        let (logger, sink) = makeLogger()
        logger.info("login", metadata: [
            "password": "hunter2",
            "accessToken": "abc123",
            "Authorization": "Bearer xyz",
            "user": "omid"
        ])
        let metadata = sink.records[0].metadata
        XCTAssertEqual(metadata["password"], "<redacted>")
        XCTAssertEqual(metadata["accessToken"], "<redacted>")
        XCTAssertEqual(metadata["Authorization"], "<redacted>")
        XCTAssertEqual(metadata["user"], "omid")
    }

    func testChildLoggerPrefixesCategoryAndSharesDestination() {
        let (logger, sink) = makeLogger(baseMetadata: ["app": "demo"])
        logger.child(category: "retry").warning("retrying")

        XCTAssertEqual(sink.records[0].category, "network.retry")
        XCTAssertEqual(sink.records[0].metadata["app"], "demo")
    }

    func testWithMetadataAttachesContextToEveryRecord() {
        let (logger, sink) = makeLogger()
        let scoped = logger.withMetadata(["requestID": "r-1"])
        scoped.info("start")
        scoped.info("done")

        XCTAssertEqual(sink.records.map { $0.metadata["requestID"] }, ["r-1", "r-1"])
        // The original logger is unchanged.
        logger.info("outside")
        XCTAssertNil(sink.records[2].metadata["requestID"])
    }

    func testEveryDestinationReceivesTheRecord() {
        let first = InMemoryLogDestination()
        let second = InMemoryLogDestination()
        let logger = StructuredLogger(
            category: "app",
            destinations: [first, second],
            now: { self.fixedDate }
        )
        logger.error("boom")
        XCTAssertEqual(first.records.count, 1)
        XCTAssertEqual(second.records.count, 1)
        XCTAssertEqual(first.records, second.records)
    }

    func testInMemoryDestinationDropsOldestBeyondCapacity() {
        let sink = InMemoryLogDestination(capacity: 3)
        let logger = StructuredLogger(
            category: "app",
            minimumLevel: .trace,
            destinations: [sink],
            now: { self.fixedDate }
        )
        for index in 0..<5 { logger.info("m\(index)") }
        XCTAssertEqual(sink.records.map(\.message), ["m2", "m3", "m4"])

        sink.removeAll()
        XCTAssertTrue(sink.records.isEmpty)
    }

    func testFormattedLineIsStableAndSorted() {
        let record = LogRecord(
            timestamp: fixedDate,
            level: .warning,
            category: "network",
            message: "Slow response",
            metadata: ["status": "200", "ms": "940"],
            source: "Feed.swift:12"
        )
        let line = record.formatted()
        XCTAssertTrue(line.contains("WARNING [network] Slow response"))
        XCTAssertTrue(line.contains("ms=940 status=200"))
        XCTAssertTrue(line.hasSuffix("(Feed.swift:12)"))
    }

    func testFormattedLineWithoutMetadataOrSource() {
        let record = LogRecord(
            timestamp: fixedDate,
            level: .info,
            category: "app",
            message: "Launched"
        )
        XCTAssertTrue(record.formatted().hasSuffix("INFO [app] Launched"))
    }
}
