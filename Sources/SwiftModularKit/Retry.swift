import Foundation

/// How a failing operation is retried: how many attempts, and how long
/// to wait between them.
///
/// Delays grow exponentially (`initialDelay * multiplier^(retry - 1)`),
/// are capped at `maxDelay`, and can be spread with `jitter` so many
/// clients failing at once do not all retry in lockstep — the classic
/// thundering-herd problem after a server outage.
///
/// ```swift
/// let policy = RetryPolicy(maxAttempts: 4, initialDelay: .milliseconds(200))
/// let data = try await Retry.run(policy: policy) {
///     try await api.fetchData()
/// }
/// ```
public struct RetryPolicy: Sendable, Equatable {
    /// Total attempts, including the first one. Always at least 1.
    public let maxAttempts: Int
    /// Wait before the first retry.
    public let initialDelay: Duration
    /// Upper bound for any single wait.
    public let maxDelay: Duration
    /// Growth factor applied after every failed attempt.
    public let multiplier: Double
    /// Random spread as a fraction of the delay, `0` (none) to `1`.
    /// A jitter of `0.2` varies each wait by up to ±20%.
    public let jitter: Double

    public init(
        maxAttempts: Int = 3,
        initialDelay: Duration = .milliseconds(300),
        maxDelay: Duration = .seconds(10),
        multiplier: Double = 2,
        jitter: Double = 0.2
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.multiplier = max(1, multiplier)
        self.jitter = min(max(jitter, 0), 1)
    }

    /// A sensible default for network calls: 3 attempts, 300 ms → 600 ms.
    public static let `default` = RetryPolicy()

    /// The wait before retry number `retry` (1 is the first retry,
    /// after the first failed attempt), before jitter is applied.
    public func baseDelay(forRetry retry: Int) -> Duration {
        guard retry >= 1 else { return .zero }
        let factor = pow(multiplier, Double(retry - 1))
        let scaled = initialDelay.seconds * factor
        return .seconds(min(scaled, maxDelay.seconds))
    }

    /// The wait before retry number `retry`, with jitter applied and
    /// the result still capped at `maxDelay`.
    public func delay(forRetry retry: Int) -> Duration {
        let base = baseDelay(forRetry: retry).seconds
        guard jitter > 0, base > 0 else { return .seconds(base) }
        let spread = Double.random(in: (1 - jitter)...(1 + jitter))
        return .seconds(min(base * spread, maxDelay.seconds))
    }
}

/// Runs an async operation, retrying failures according to a policy.
public enum Retry {
    /// Executes `operation`, retrying on failure until it succeeds,
    /// `policy.maxAttempts` is reached, or `shouldRetry` returns `false`.
    ///
    /// `CancellationError` is never retried: a cancelled task stops
    /// immediately, whether cancellation happens inside `operation`
    /// or while waiting between attempts. The last error is rethrown
    /// when attempts run out.
    ///
    /// - Parameters:
    ///   - policy: Attempt count and backoff timing.
    ///   - shouldRetry: Decide per error whether another attempt makes
    ///     sense (for example, retry a timeout but not a 404).
    ///   - onRetry: Called before each wait with the error and the
    ///     upcoming attempt number (2 for the first retry) — handy
    ///     for logging or metrics.
    ///   - operation: The work to attempt. It must be safe to run
    ///     more than once.
    public static func run<T: Sendable>(
        policy: RetryPolicy = .default,
        shouldRetry: @Sendable (Error) -> Bool = { _ in true },
        onRetry: @Sendable (Error, Int) -> Void = { _, _ in },
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < policy.maxAttempts, shouldRetry(error) else {
                    throw error
                }
                onRetry(error, attempt + 1)
                try await Task.sleep(for: policy.delay(forRetry: attempt))
                attempt += 1
            }
        }
    }
}

private extension Duration {
    var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
