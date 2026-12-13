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
- [ ] Keychain wrapper with Codable support
- [ ] SwiftUI loading-state components

## License

MIT

## Connect

- Instagram: [@iswiftcode](https://www.instagram.com/iswiftcode) — Swift & SwiftUI tips
- LinkedIn: [Omid Zaheri](https://www.linkedin.com/in/omidzaheri/)
- X: [@zaheri_omid](https://x.com/zaheri_omid)
- Website: [omidzaheri.ir](https://omidzaheri.ir/)
