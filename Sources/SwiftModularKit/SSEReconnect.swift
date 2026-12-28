import Foundation

/// Why an SSE connection ended, from the client's point of view.
public enum SSEDisconnectReason: Sendable, Equatable {
    /// The server closed the stream (cleanly or not).
    case streamEnded
    /// A transport failure: DNS, TLS, timeout, connection reset…
    case networkError
    /// The server answered with a non-200 status instead of a stream.
    case httpStatus(Int)
    /// The user or the app cancelled. Never reconnect after this.
    case cancelled

    /// Whether reconnecting could ever succeed.
    ///
    /// Per the SSE specification a `204 No Content` tells the client to
    /// stop reconnecting. Auth and client errors (400/401/403/404/410/
    /// 422) will fail identically on retry, so they are fatal too.
    /// Rate limiting (429), request timeout (408), too-early (425) and
    /// every 5xx are worth another attempt.
    public var isRetryable: Bool {
        switch self {
        case .streamEnded, .networkError:
            return true
        case .cancelled:
            return false
        case .httpStatus(let status):
            if status == 408 || status == 425 || status == 429 { return true }
            return (500...599).contains(status)
        }
    }
}

/// What to do after an SSE disconnect.
public enum SSEReconnectDecision: Sendable, Equatable {
    /// Wait `delay`, then reconnect sending `headers` — which carry
    /// `Last-Event-ID` when the stream provided ids, so the server can
    /// resume where it left off instead of replaying from the start.
    case reconnect(after: Duration, headers: [String: String])
    /// Stop. The reason was fatal, or the attempt budget ran out.
    case giveUp
}

/// Backoff and resume planning for a reconnecting SSE client.
///
/// Token streams drop: proxies time out, phones switch networks,
/// servers restart mid-reply. `SSEParser` handles the bytes;
/// `SSEReconnectPlanner` handles the decision of whether and when to
/// reconnect, and what to send so the stream resumes instead of
/// restarting. It is a pure value type — no sockets, no timers — so
/// the whole policy is unit-testable and the actual `URLSession` loop
/// stays in your app:
///
/// ```swift
/// var planner = SSEReconnectPlanner()
/// // …on each event: planner.observe(event)
/// // …on disconnect:
/// switch planner.planReconnect(after: .networkError) {
/// case .reconnect(let delay, let headers):
///     try await Task.sleep(for: delay)
///     request.allHTTPHeaderFields = headers
///     // reconnect; call planner.connectionEstablished() on HTTP 200
/// case .giveUp:
///     break
/// }
/// ```
public struct SSEReconnectPlanner: Sendable, Equatable {
    /// Maximum reconnect attempts in a row before giving up.
    /// A successful connection resets the count.
    public let maxAttempts: Int
    /// Wait before the first reconnect.
    public let baseDelay: Duration
    /// Upper bound for any single wait, server `retry:` hints included.
    public let maxDelay: Duration
    /// Growth factor applied after every failed attempt.
    public let multiplier: Double
    /// Random spread as a fraction of the delay, `0` (none) to `1`,
    /// so a fleet of clients dropped by the same outage does not
    /// reconnect in lockstep.
    public let jitter: Double

    /// Consecutive reconnect attempts planned since the last
    /// successful connection.
    public private(set) var attemptCount: Int = 0
    /// Last `id:` the stream sent, echoed back as `Last-Event-ID`.
    public private(set) var lastEventID: String?
    /// Last `retry:` hint the stream sent, in milliseconds.
    public private(set) var serverRetryMilliseconds: Int?

    public init(
        maxAttempts: Int = 8,
        baseDelay: Duration = .seconds(1),
        maxDelay: Duration = .seconds(30),
        multiplier: Double = 2,
        jitter: Double = 0.2
    ) {
        self.maxAttempts = max(0, maxAttempts)
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.multiplier = max(1, multiplier)
        self.jitter = min(max(jitter, 0), 1)
    }

    /// Record a received event: its `id:` becomes the resume point and
    /// its `retry:` field, when present, replaces the computed backoff
    /// for the next reconnect (clamped to `maxDelay`, so a hostile or
    /// buggy server cannot park the client forever — or spin it).
    public mutating func observe(_ event: ServerSentEvent) {
        if let id = event.id { lastEventID = id }
        if let retry = event.retryMilliseconds { serverRetryMilliseconds = retry }
    }

    /// Call when a (re)connection succeeds with HTTP 200. Resets the
    /// attempt budget; the resume point is kept.
    public mutating func connectionEstablished() {
        attemptCount = 0
    }

    /// Headers for the next connection attempt.
    public var requestHeaders: [String: String] {
        var headers = [
            "Accept": "text/event-stream",
            "Cache-Control": "no-cache",
        ]
        if let lastEventID { headers["Last-Event-ID"] = lastEventID }
        return headers
    }

    /// Decide whether to reconnect after a disconnect, and how.
    ///
    /// `randomUnit` is the jitter source (`0...1`); it is a parameter
    /// so tests can pin the delay exactly. Production callers use the
    /// default.
    public mutating func planReconnect(
        after reason: SSEDisconnectReason,
        randomUnit: Double = Double.random(in: 0...1)
    ) -> SSEReconnectDecision {
        guard reason.isRetryable, attemptCount < maxAttempts else {
            return .giveUp
        }
        attemptCount += 1
        return .reconnect(
            after: delay(forAttempt: attemptCount, randomUnit: randomUnit),
            headers: requestHeaders
        )
    }

    /// The wait before reconnect attempt `attempt` (1 is the first),
    /// before it is planned. A server `retry:` hint replaces the
    /// exponential backoff; either way the result is clamped to
    /// `maxDelay` and spread by `jitter`.
    public func delay(forAttempt attempt: Int, randomUnit: Double = 0.5) -> Duration {
        guard attempt >= 1 else { return .zero }
        let base: Double
        if let hint = serverRetryMilliseconds {
            base = Double(max(0, hint)) / 1000
        } else {
            base = baseDelay.secondsValue * pow(multiplier, Double(attempt - 1))
        }
        let clamped = min(base, maxDelay.secondsValue)
        guard jitter > 0, clamped > 0 else { return .milliseconds(Int((clamped * 1000).rounded())) }
        let unit = min(max(randomUnit, 0), 1)
        let spread = 1 - jitter + 2 * jitter * unit
        let spreaded = min(clamped * spread, maxDelay.secondsValue)
        // Round to whole milliseconds: backoff math in Double otherwise
        // leaks values like 2.4000000000000004 s to callers and logs.
        return .milliseconds(Int((spreaded * 1000).rounded()))
    }
}

private extension Duration {
    var secondsValue: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
