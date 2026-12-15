import Foundation

/// The state of a screen (or a section of one) that loads its content.
///
/// Modelling loading as one enum instead of separate `isLoading`,
/// `error`, and `items` properties makes impossible combinations —
/// loading *and* failed, an error with fresh content — unrepresentable,
/// and gives every screen the same four cases to render.
///
/// ```swift
/// @State private var state: LoadingState<[Photo], Error> = .idle
///
/// var body: some View {
///     LoadingStateView(state: state, retry: load) { photos in
///         List(photos) { PhotoRow(photo: $0) }
///     }
/// }
/// ```
///
/// `loading` carries the previous value when there is one, so a
/// pull-to-refresh can keep showing stale content under a spinner
/// instead of blanking the screen.
public enum LoadingState<Value, Failure: Error> {
    /// Nothing has been requested yet.
    case idle
    /// A load is in flight. `previous` is the last loaded value, if any.
    case loading(previous: Value?)
    /// Content is available.
    case loaded(Value)
    /// The last load failed and there is no content to show.
    case failed(Failure)

    /// The current value: the loaded content, or the previous content
    /// while a refresh is in flight.
    public var value: Value? {
        switch self {
        case .loaded(let value):
            return value
        case .loading(let previous):
            return previous
        case .idle, .failed:
            return nil
        }
    }

    /// The failure, when the last load failed.
    public var error: Failure? {
        if case .failed(let error) = self { return error }
        return nil
    }

    public var isIdle: Bool {
        if case .idle = self { return true }
        return false
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    public var isLoaded: Bool {
        if case .loaded = self { return true }
        return false
    }

    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    /// Whether there is content to display, fresh or stale.
    public var hasValue: Bool { value != nil }

    /// The state to show while (re)loading: keeps any current value as
    /// `previous` so the UI can stay populated during a refresh.
    public func loadingKeepingPrevious() -> LoadingState<Value, Failure> {
        .loading(previous: value)
    }

    /// Transforms the loaded (or previous) value, leaving the other
    /// cases untouched. Handy for mapping models to view models.
    public func map<NewValue>(
        _ transform: (Value) -> NewValue
    ) -> LoadingState<NewValue, Failure> {
        switch self {
        case .idle:
            return .idle
        case .loading(let previous):
            return .loading(previous: previous.map(transform))
        case .loaded(let value):
            return .loaded(transform(value))
        case .failed(let error):
            return .failed(error)
        }
    }

    /// Runs `operation` and folds the outcome into a state:
    /// success becomes `loaded`, a thrown `Failure` becomes `failed`.
    ///
    /// Cancellation is not a failure — if the task is cancelled the
    /// previous value comes back as `loaded` (or `idle` when there is
    /// none), so leaving a screen never flashes an error.
    public static func load(
        previous: Value? = nil,
        operation: () async throws -> Value
    ) async -> LoadingState<Value, Failure> where Failure == Error {
        do {
            return .loaded(try await operation())
        } catch is CancellationError {
            return previous.map(LoadingState.loaded) ?? .idle
        } catch {
            return .failed(error)
        }
    }
}

extension LoadingState: Equatable where Value: Equatable, Failure: Equatable {}
extension LoadingState: Sendable where Value: Sendable, Failure: Sendable {}

#if canImport(SwiftUI)
import SwiftUI

/// Renders a `LoadingState`, one builder per case.
///
/// The convenience initializer covers the common screen — spinner while
/// loading, error with a retry button on failure, your content when
/// loaded — and the full initializer lets a screen customize every case.
public struct LoadingStateView<
    Value,
    Failure: Error,
    Idle: View,
    Loading: View,
    Loaded: View,
    Failed: View
>: View {
    private let state: LoadingState<Value, Failure>
    private let idle: () -> Idle
    private let loading: (Value?) -> Loading
    private let loaded: (Value) -> Loaded
    private let failed: (Failure) -> Failed

    public init(
        state: LoadingState<Value, Failure>,
        @ViewBuilder idle: @escaping () -> Idle,
        @ViewBuilder loading: @escaping (Value?) -> Loading,
        @ViewBuilder loaded: @escaping (Value) -> Loaded,
        @ViewBuilder failed: @escaping (Failure) -> Failed
    ) {
        self.state = state
        self.idle = idle
        self.loading = loading
        self.loaded = loaded
        self.failed = failed
    }

    public var body: some View {
        switch state {
        case .idle:
            idle()
        case .loading(let previous):
            loading(previous)
        case .loaded(let value):
            loaded(value)
        case .failed(let error):
            failed(error)
        }
    }
}

/// A centered spinner with an optional caption, shown while loading.
public struct LoadingSpinnerView: View {
    private let caption: String?

    public init(caption: String? = nil) {
        self.caption = caption
    }

    public var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            if let caption {
                Text(caption)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The default failure screen: what went wrong, and a way to retry.
public struct LoadingErrorView<Failure: Error>: View {
    private let error: Failure
    private let retry: (() -> Void)?

    public init(error: Failure, retry: (() -> Void)? = nil) {
        self.error = error
        self.retry = retry
    }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(error.localizedDescription)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let retry {
                Button("Try Again", action: retry)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension LoadingStateView
where Idle == EmptyView, Loading == LoadingSpinnerView, Failed == LoadingErrorView<Failure> {
    /// The common screen: nothing when idle, a spinner while loading
    /// (previous content is not shown), an error with retry on failure.
    public init(
        state: LoadingState<Value, Failure>,
        retry: (() -> Void)? = nil,
        @ViewBuilder loaded: @escaping (Value) -> Loaded
    ) {
        self.init(
            state: state,
            idle: { EmptyView() },
            loading: { _ in LoadingSpinnerView() },
            loaded: loaded,
            failed: { LoadingErrorView(error: $0, retry: retry) }
        )
    }
}
#endif
