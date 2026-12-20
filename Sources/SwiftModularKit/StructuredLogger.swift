import Foundation

/// Severity of a log record, ordered from most to least verbose.
///
/// Levels compare by severity, so a logger's minimum level is a plain
/// `record.level >= minimumLevel` check.
public enum LogLevel: Int, Sendable, Equatable, Comparable, CaseIterable {
    case trace = 0
    case debug
    case info
    case warning
    case error
    case fault

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Short uppercase label used in formatted output.
    public var label: String {
        switch self {
        case .trace: return "TRACE"
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARNING"
        case .error: return "ERROR"
        case .fault: return "FAULT"
        }
    }
}

/// One structured log entry: a message plus the context needed to
/// filter, group, and search it later — instead of a bare `print`
/// string that is gone the moment it scrolls past.
public struct LogRecord: Sendable, Equatable {
    public let timestamp: Date
    public let level: LogLevel
    /// Subsystem or feature area, e.g. `"network"` or `"checkout"`.
    public let category: String
    public let message: String
    /// Key/value context. Values for sensitive keys are redacted by
    /// ``StructuredLogger`` before a record is created.
    public let metadata: [String: String]
    /// `"File.swift:42"` of the call site, when captured.
    public let source: String?

    public init(
        timestamp: Date,
        level: LogLevel,
        category: String,
        message: String,
        metadata: [String: String] = [:],
        source: String? = nil
    ) {
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.metadata = metadata
        self.source = source
    }

    /// One-line plain-text rendering:
    /// `2026-12-20T07:39:36Z INFO [network] Loaded feed count=20`
    ///
    /// Metadata keys are sorted so the output is stable and diffable.
    public func formatted() -> String {
        let stamp = ISO8601DateFormatter().string(from: timestamp)
        var line = "\(stamp) \(level.label) [\(category)] \(message)"
        for key in metadata.keys.sorted() {
            line += " \(key)=\(metadata[key] ?? "")"
        }
        if let source {
            line += " (\(source))"
        }
        return line
    }
}

/// Where records go: the console, a file, a crash reporter, a test
/// double. Destinations receive only records at or above the
/// logger's minimum level.
public protocol LogDestination: Sendable {
    func write(_ record: LogRecord)
}

/// Prints each record's ``LogRecord/formatted()`` line to stdout.
public struct ConsoleLogDestination: LogDestination {
    public init() {}

    public func write(_ record: LogRecord) {
        print(record.formatted())
    }
}

/// Keeps records in memory, oldest first. Useful in tests and for an
/// in-app diagnostics screen ("share recent logs").
///
/// Bounded: once `capacity` records are stored, the oldest are
/// dropped, so a long session cannot grow it without limit.
public final class InMemoryLogDestination: LogDestination, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [LogRecord] = []
    public let capacity: Int

    public init(capacity: Int = 500) {
        self.capacity = max(1, capacity)
    }

    public func write(_ record: LogRecord) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(record)
        if storage.count > capacity {
            storage.removeFirst(storage.count - capacity)
        }
    }

    /// Snapshot of the stored records, oldest first.
    public var records: [LogRecord] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll()
    }
}

/// A category-scoped structured logger.
///
/// One logger per feature area, all writing to shared destinations:
///
/// ```swift
/// let log = StructuredLogger(category: "network")
/// log.info("Loaded feed", metadata: ["count": "\(items.count)"])
/// log.error("Request failed", metadata: ["status": "503"])
///
/// let checkout = log.child(category: "checkout")
/// ```
///
/// Messages are `@autoclosure`s, so a filtered-out debug line never
/// pays to build its string. Metadata values whose key looks
/// sensitive (`password`, `token`, `secret`, `authorization`, …)
/// are replaced with `<redacted>` before any destination sees them.
public struct StructuredLogger: Sendable {
    public let category: String
    public let minimumLevel: LogLevel
    /// Attached to every record; per-call metadata wins on conflicts.
    public let baseMetadata: [String: String]

    private let destinations: [any LogDestination]
    private let now: @Sendable () -> Date

    /// Key fragments (matched case-insensitively) whose metadata
    /// values are redacted.
    public static let sensitiveKeyFragments = [
        "password", "passwd", "token", "secret",
        "authorization", "api_key", "apikey", "credential"
    ]

    public init(
        category: String,
        minimumLevel: LogLevel = .info,
        baseMetadata: [String: String] = [:],
        destinations: [any LogDestination] = [ConsoleLogDestination()],
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.category = category
        self.minimumLevel = minimumLevel
        self.baseMetadata = baseMetadata
        self.destinations = destinations
        self.now = now
    }

    /// Whether a record at `level` would be written. Check this
    /// before building expensive metadata.
    public func isEnabled(_ level: LogLevel) -> Bool {
        level >= minimumLevel
    }

    /// A logger for a sub-area, sharing destinations, minimum level,
    /// and base metadata: `"network"` → `"network.retry"`.
    public func child(category suffix: String) -> StructuredLogger {
        StructuredLogger(
            category: "\(category).\(suffix)",
            minimumLevel: minimumLevel,
            baseMetadata: baseMetadata,
            destinations: destinations,
            now: now
        )
    }

    /// A copy of this logger with extra base metadata merged in —
    /// e.g. a request or session identifier attached once, then
    /// present on every line that flow emits.
    public func withMetadata(_ extra: [String: String]) -> StructuredLogger {
        StructuredLogger(
            category: category,
            minimumLevel: minimumLevel,
            baseMetadata: baseMetadata.merging(extra) { _, new in new },
            destinations: destinations,
            now: now
        )
    }

    public func log(
        _ level: LogLevel,
        _ message: @autoclosure () -> String,
        metadata: [String: String] = [:],
        file: String = #fileID,
        line: Int = #line
    ) {
        write(level, message: message, metadata: metadata, file: file, line: line)
    }

    private func write(
        _ level: LogLevel,
        message: () -> String,
        metadata: [String: String],
        file: String,
        line: Int
    ) {
        guard isEnabled(level) else { return }
        let merged = baseMetadata.merging(metadata) { _, new in new }
        let record = LogRecord(
            timestamp: now(),
            level: level,
            category: category,
            message: message(),
            metadata: Self.redacting(merged),
            source: "\(file):\(line)"
        )
        for destination in destinations {
            destination.write(record)
        }
    }

    public func trace(_ message: @autoclosure () -> String, metadata: [String: String] = [:], file: String = #fileID, line: Int = #line) {
        write(.trace, message: message, metadata: metadata, file: file, line: line)
    }

    public func debug(_ message: @autoclosure () -> String, metadata: [String: String] = [:], file: String = #fileID, line: Int = #line) {
        write(.debug, message: message, metadata: metadata, file: file, line: line)
    }

    public func info(_ message: @autoclosure () -> String, metadata: [String: String] = [:], file: String = #fileID, line: Int = #line) {
        write(.info, message: message, metadata: metadata, file: file, line: line)
    }

    public func warning(_ message: @autoclosure () -> String, metadata: [String: String] = [:], file: String = #fileID, line: Int = #line) {
        write(.warning, message: message, metadata: metadata, file: file, line: line)
    }

    public func error(_ message: @autoclosure () -> String, metadata: [String: String] = [:], file: String = #fileID, line: Int = #line) {
        write(.error, message: message, metadata: metadata, file: file, line: line)
    }

    public func fault(_ message: @autoclosure () -> String, metadata: [String: String] = [:], file: String = #fileID, line: Int = #line) {
        write(.fault, message: message, metadata: metadata, file: file, line: line)
    }

    static func redacting(_ metadata: [String: String]) -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: metadata.map { key, value in
                let lowered = key.lowercased()
                let sensitive = sensitiveKeyFragments.contains { lowered.contains($0) }
                return (key, sensitive ? "<redacted>" : value)
            }
        )
    }
}
