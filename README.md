# SwiftModularKit

Small, focused Swift modules for modular iOS apps — built in public, one
module at a time.

## Modules

### AsyncCache

An actor-isolated in-memory cache with per-entry TTL and cache-aside loading.
Feature modules depend on this tiny target instead of each rolling their own
dictionary + lock.

```swift
let cache = AsyncCache<String, Data>(defaultTTL: 60)

await cache.set(data, forKey: "avatar")
let cached = await cache.value(forKey: "avatar")

// Cache-aside: load once, reuse until expiry
let config = try await cache.value(forKey: "config") {
    try await api.fetchConfig()
}
```

### Debouncer / Throttler

Actor-isolated timing helpers for search-as-you-type, scroll handlers, and
anywhere rapid calls must not turn into rapid work. `Debouncer` waits for a
quiet period and runs only the latest action; `Throttler` runs the first call
immediately, coalesces calls inside the interval, and runs the latest one
when the interval ends (leading/trailing behaviour is configurable).

```swift
let debouncer = Debouncer(interval: .milliseconds(300))
await debouncer.schedule { await search(query) }   // only the last query runs
await debouncer.flush()                            // or run it right now

let throttler = Throttler(interval: .milliseconds(500))
await throttler.schedule { await refresh() }       // at most twice a second
```

### Retry

Exponential-backoff retries for network calls and other transient
failures. Delays double after each failed attempt (capped, with jitter
so clients don't retry in lockstep), `shouldRetry` decides per error
whether another attempt makes sense, and cancellation is never retried.

```swift
let policy = RetryPolicy(maxAttempts: 4, initialDelay: .milliseconds(200))

let data = try await Retry.run(
    policy: policy,
    shouldRetry: { ($0 as? URLError)?.code != .cancelled }
) {
    try await api.fetchData()
}
```

### Keychain

A small, typed wrapper over the Keychain for secrets like auth tokens.
Store `Data`, `String`, or any `Codable` value under a string key;
reading a missing key returns `nil`, real failures throw a
`KeychainError` that names the Security status. Accessibility is
configurable per instance (default: `afterFirstUnlockThisDeviceOnly`,
so tokens survive background refresh but never sync to another
device), and the storage backend is injectable — tests use the
in-memory backend and never touch the real keychain.

```swift
let keychain = Keychain(service: "com.example.app")

try keychain.set(refreshToken, forKey: "refreshToken")
let token = try keychain.string(forKey: "refreshToken")

try keychain.set(session, forKey: "session")            // Codable
let restored = try keychain.value(forKey: "session", as: Session.self)

try keychain.removeValue(forKey: "refreshToken")       // on logout
```

### LoadingState

One enum for everything a loading screen can be — `idle`, `loading`
(carrying the previous value, so refresh keeps stale content on
screen), `loaded`, or `failed` — instead of separate `isLoading` /
`error` / `items` properties that can contradict each other.
`LoadingStateView` renders each case, with a spinner and an
error-with-retry screen by default; cancellation folds back to the
previous value instead of flashing an error.

```swift
@State private var state: LoadingState<[Photo], Error> = .idle

var body: some View {
    LoadingStateView(state: state, retry: load) { photos in
        List(photos) { PhotoRow(photo: $0) }
    }
    .task { await load() }
}

func load() async {
    state = state.loadingKeepingPrevious()
    state = await .load(previous: state.value) { try await api.photos() }
}
```

### APIClient

A typed API client built on `Retry`. Endpoints are values that carry
their response type, so call sites have no URL strings and no manual
decoding. Transient failures (429, 5xx, transport errors) retry with
exponential backoff — but only for idempotent methods unless the
endpoint opts in, so a `POST` is never silently sent twice. The
transport is injectable for tests, the bearer token is read fresh on
every attempt (pair it with `Keychain`), and every failure surfaces
as one typed `APIError`.

```swift
struct User: Decodable, Sendable { let id: Int; let name: String }

extension Endpoint where Response == User {
    static func user(id: Int) -> Endpoint<User> {
        Endpoint(path: "users/\(id)")
    }
}

let client = APIClient(
    baseURL: URL(string: "https://api.example.com/v1")!,
    tokenProvider: { try? keychain.string(forKey: "accessToken") }
)

let user = try await client.send(.user(id: 42))
let created = try await client.send(
    Endpoint<User>.json(path: "users", body: CreateUser(name: "Grace"))
)
```

## Requirements

- iOS 16+ / macOS 13+
- Swift 5.9+

## Installation

Add the package in Xcode via **File → Add Package Dependencies**, or in
`Package.swift`:

```swift
.package(url: "https://github.com/omidzaheri/SwiftModularKit", from: "0.1.0")
```

## Roadmap

- [x] AsyncCache — TTL cache with cache-aside loading
- [x] Debouncer / throttler for search and text input
- [x] Retry policy with exponential backoff
- [x] Keychain wrapper with Codable support
- [x] SwiftUI loading-state components
- [x] Typed API client on top of Retry
- [ ] Image downloader with AsyncCache backing

## License

MIT

## Connect

- Instagram: [@iswiftcode](https://www.instagram.com/iswiftcode) — Swift & SwiftUI tips
- LinkedIn: [Omid Zaheri](https://www.linkedin.com/in/omidzaheri/)
- X: [@zaheri_omid](https://x.com/zaheri_omid)
- Website: [omidzaheri.ir](https://omidzaheri.ir/)
