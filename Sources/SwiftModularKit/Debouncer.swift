import Foundation

/// Coalesces rapid calls into a single execution after a quiet period.
///
/// The classic use case is search-as-you-type: every keystroke calls
/// `schedule`, and only when the user pauses for `interval` does the
/// latest action actually run.
///
/// ```swift
/// let debouncer = Debouncer(interval: .milliseconds(300))
/// await debouncer.schedule { await search(query) }
/// ```
public actor Debouncer {
    private let interval: Duration
    private var pendingTask: Task<Void, Never>?
    private var pendingAction: (@Sendable () async -> Void)?
    private var generation = 0

    /// Creates a debouncer.
    /// - Parameter interval: Quiet period that must elapse before the
    ///   latest scheduled action runs.
    public init(interval: Duration = .milliseconds(300)) {
        self.interval = interval
    }

    /// Schedules `action`, replacing any action still waiting.
    /// The action runs only if no newer call arrives within `interval`.
    public func schedule(_ action: @escaping @Sendable () async -> Void) {
        generation += 1
        let current = generation
        pendingAction = action
        pendingTask?.cancel()
        pendingTask = Task {
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            await self.runPending(generation: current)
        }
    }

    /// Drops the pending action, if any, without running it.
    public func cancel() {
        generation += 1
        pendingTask?.cancel()
        pendingTask = nil
        pendingAction = nil
    }

    /// Runs the pending action immediately, if there is one.
    public func flush() async {
        pendingTask?.cancel()
        pendingTask = nil
        guard let action = pendingAction else { return }
        pendingAction = nil
        await action()
    }

    /// Whether an action is currently waiting for its quiet period.
    public var isPending: Bool { pendingAction != nil }

    private func runPending(generation expected: Int) async {
        guard generation == expected, let action = pendingAction else { return }
        pendingAction = nil
        pendingTask = nil
        await action()
    }
}

/// Limits how often an action can run, no matter how often it is requested.
///
/// With the default leading + trailing behaviour the first call runs
/// immediately, calls inside the interval are coalesced, and the latest
/// one runs once the interval ends — ideal for scroll handlers, resize
/// events, and button taps that must not fire twice.
///
/// ```swift
/// let throttler = Throttler(interval: .milliseconds(500))
/// await throttler.schedule { await refresh() }
/// ```
public actor Throttler {
    private let interval: Duration
    private let leading: Bool
    private let trailing: Bool
    private let clock = ContinuousClock()
    private var lastExecutedAt: ContinuousClock.Instant?
    private var pendingTask: Task<Void, Never>?
    private var pendingAction: (@Sendable () async -> Void)?
    private var generation = 0

    /// Creates a throttler.
    /// - Parameters:
    ///   - interval: Minimum spacing between executions.
    ///   - leading: Run the first call of a burst immediately.
    ///   - trailing: Run the latest coalesced call when the interval ends.
    public init(interval: Duration = .milliseconds(500), leading: Bool = true, trailing: Bool = true) {
        self.interval = interval
        self.leading = leading
        self.trailing = trailing
    }

    /// Requests execution of `action`, subject to the throttle interval.
    public func schedule(_ action: @escaping @Sendable () async -> Void) async {
        let now = clock.now
        let elapsed = lastExecutedAt.map { $0.duration(to: now) } ?? interval

        if elapsed >= interval {
            if leading {
                lastExecutedAt = now
                await action()
            } else if trailing {
                lastExecutedAt = now
                scheduleTrailing(action, after: interval)
            }
            return
        }

        guard trailing else { return }
        scheduleTrailing(action, after: interval - elapsed)
    }

    /// Drops any coalesced trailing action without running it.
    public func cancel() {
        generation += 1
        pendingTask?.cancel()
        pendingTask = nil
        pendingAction = nil
    }

    /// Whether a trailing action is waiting for the interval to end.
    public var isPending: Bool { pendingAction != nil }

    private func scheduleTrailing(_ action: @escaping @Sendable () async -> Void, after delay: Duration) {
        generation += 1
        let current = generation
        pendingAction = action
        pendingTask?.cancel()
        pendingTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self.runPending(generation: current)
        }
    }

    private func runPending(generation expected: Int) async {
        guard generation == expected, let action = pendingAction else { return }
        pendingAction = nil
        pendingTask = nil
        lastExecutedAt = clock.now
        await action()
    }
}
