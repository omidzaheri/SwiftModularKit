import Foundation

/// What one step of an agent run is doing.
public enum AgentStepKind: Sendable, Equatable, Codable {
    /// The model is reasoning / generating, no tool involved yet.
    case thinking
    /// A tool call, named so the UI can say "calling `get_weather`…".
    case toolCall(name: String)
    /// A message shown to (or received from) the user.
    case message
    /// The run is blocked until a human approves or rejects an action.
    case approval
}

/// Lifecycle of one step. Terminal states never change again: a late
/// duplicate event (a retried stream, a double tap) must not rewrite
/// history the user already saw.
public enum AgentStepState: Sendable, Equatable, Codable {
    case pending
    case running
    case waitingApproval
    case succeeded
    case failed(reason: String)
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled: return true
        case .pending, .running, .waitingApproval: return false
        }
    }

    /// Needs a human right now — the badge on the app icon, the
    /// "approve from your phone" moment.
    public var needsAttention: Bool { self == .waitingApproval }
}

/// One row of an agent run timeline.
public struct AgentStep: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let kind: AgentStepKind
    public var title: String
    public internal(set) var state: AgentStepState
    public let startedAt: Date
    public internal(set) var finishedAt: Date?

    /// How long the step took, once finished. `nil` while it is live,
    /// so the UI can show a ticking timer instead of a frozen number.
    public var duration: TimeInterval? {
        finishedAt.map { $0.timeIntervalSince(startedAt) }
    }
}

/// Everything that can happen to a run, as values. Feed events in
/// order — from a live stream, a replayed trace, or a test — and the
/// timeline folds them into renderable state. Keeping the events as
/// data is what makes a run exportable for tracing/eval tools later.
public enum AgentRunEvent: Sendable, Equatable {
    case thinkingStarted(id: String, title: String)
    case toolCallStarted(id: String, name: String, title: String)
    case messageAppended(id: String, title: String)
    case approvalRequested(id: String, title: String)
    case approvalResolved(id: String, approved: Bool)
    case stepSucceeded(id: String)
    case stepFailed(id: String, reason: String)
    case runFinished
    case runFailed(reason: String)
    case runCancelled
}

/// The pure, testable state behind an agent HUD: an ordered list of
/// steps with states, durations, progress, and the one step that
/// needs the user. Your SwiftUI view renders `steps`; this type owns
/// the transitions, including the awkward ones — events for unknown
/// ids are ignored, terminal steps are immutable, and finishing a
/// run settles every step still in flight so nothing spins forever.
///
/// Pair it with `ToolCallStreamAccumulator`: when a streamed tool
/// call's arguments become `.valid`, emit `.toolCallStarted`; when
/// your tool returns, emit `.stepSucceeded` / `.stepFailed`.
///
/// The clock is injected per event (`at:`) so tests and trace replays
/// are deterministic; pass `Date()` from live code.
public struct AgentRunTimeline: Sendable, Equatable, Codable {
    public private(set) var steps: [AgentStep] = []
    public private(set) var startedAt: Date?
    public private(set) var finishedAt: Date?
    /// Set when the whole run failed or was cancelled, even if
    /// individual steps had already succeeded.
    public private(set) var failureReason: String?

    public init() {}

    public var isFinished: Bool { finishedAt != nil }

    /// The step currently doing work, if any (the last one started
    /// that has not reached a terminal state).
    public var activeStep: AgentStep? {
        steps.last { !$0.state.isTerminal }
    }

    /// Steps blocked on a human decision, oldest first.
    public var stepsNeedingAttention: [AgentStep] {
        steps.filter { $0.state.needsAttention }
    }

    public var needsAttention: Bool { !stepsNeedingAttention.isEmpty }

    /// Terminal steps over total steps, `0...1`. An empty timeline
    /// reports `0` rather than pretending to be done.
    public var progress: Double {
        guard !steps.isEmpty else { return 0 }
        let done = steps.filter { $0.state.isTerminal }.count
        return Double(done) / Double(steps.count)
    }

    public var totalDuration: TimeInterval? {
        guard let startedAt, let finishedAt else { return nil }
        return finishedAt.timeIntervalSince(startedAt)
    }

    /// The finished step that took longest — usually the one worth
    /// optimising, caching, or showing a progress hint for.
    public var slowestStep: AgentStep? {
        steps
            .filter { $0.duration != nil }
            .max { ($0.duration ?? 0) < ($1.duration ?? 0) }
    }

    public func step(id: String) -> AgentStep? {
        steps.first { $0.id == id }
    }

    /// Fold one event into the timeline. Events arriving after the
    /// run has finished are ignored: a stream that reconnects and
    /// replays its tail must not resurrect a completed run.
    public mutating func apply(_ event: AgentRunEvent, at date: Date = Date()) {
        guard !isFinished else { return }
        if startedAt == nil { startedAt = date }

        switch event {
        case .thinkingStarted(let id, let title):
            append(id: id, kind: .thinking, title: title, state: .running, at: date)
        case .toolCallStarted(let id, let name, let title):
            append(id: id, kind: .toolCall(name: name), title: title, state: .running, at: date)
        case .messageAppended(let id, let title):
            append(id: id, kind: .message, title: title, state: .running, at: date)
            settle(id: id, to: .succeeded, at: date)
        case .approvalRequested(let id, let title):
            append(id: id, kind: .approval, title: title, state: .waitingApproval, at: date)
        case .approvalResolved(let id, let approved):
            settle(id: id, to: approved ? .succeeded : .cancelled, at: date)
        case .stepSucceeded(let id):
            settle(id: id, to: .succeeded, at: date)
        case .stepFailed(let id, let reason):
            settle(id: id, to: .failed(reason: reason), at: date)
        case .runFinished:
            finish(at: date, settlingInFlightTo: .succeeded)
        case .runFailed(let reason):
            failureReason = reason
            finish(at: date, settlingInFlightTo: .failed(reason: reason))
        case .runCancelled:
            finish(at: date, settlingInFlightTo: .cancelled)
        }
    }

    /// A duplicate start for an id already on the timeline is ignored,
    /// so replaying a stream from `Last-Event-ID` cannot double rows.
    private mutating func append(
        id: String, kind: AgentStepKind, title: String,
        state: AgentStepState, at date: Date
    ) {
        guard step(id: id) == nil else { return }
        steps.append(AgentStep(
            id: id, kind: kind, title: title, state: state,
            startedAt: date, finishedAt: nil
        ))
    }

    private mutating func settle(id: String, to state: AgentStepState, at date: Date) {
        guard let index = steps.firstIndex(where: { $0.id == id }),
              !steps[index].state.isTerminal else { return }
        steps[index].state = state
        steps[index].finishedAt = date
    }

    private mutating func finish(at date: Date, settlingInFlightTo state: AgentStepState) {
        for index in steps.indices where !steps[index].state.isTerminal {
            steps[index].state = state
            steps[index].finishedAt = date
        }
        finishedAt = date
    }
}
