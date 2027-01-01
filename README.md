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

### ImageDownloader

Image data with an `AsyncCache` in front of the network, built from
the kit's own modules: `AsyncCache` holds the bytes with a TTL,
`Retry` rides out transient failures (429, 5xx, transport errors),
and the transport is the same injectable `APITransport` `APIClient`
uses. Concurrent requests for the same URL coalesce into one
download — ten cells showing the same avatar make one network call,
not ten — failures are never cached, and a 2xx answer whose
`Content-Type` is not an image (the classic HTML error page) is
rejected instead of handed to `UIImage`.

```swift
let downloader = ImageDownloader()

let data = try await downloader.data(for: avatarURL)
image = UIImage(data: data)

await downloader.prefetch(upcomingURLs)        // warm the cache early
let cached = await downloader.cachedData(for: avatarURL)  // no network
await downloader.removeCachedData(for: avatarURL)         // after a change
```

### Pagination

Cursor-based pagination for list endpoints, without the pile of
`isLoading` / `hasMore` / `currentPage` flags in the view. The fetch
closure receives the cursor for the page to load (`nil` for the
first) and returns the page plus the next cursor; the `Paginator`
handles the rest. Concurrent `loadNext()` calls coalesce into one
fetch, items are de-duplicated by `id` so overlapping pages never
show a row twice, a failed fetch leaves items and cursor untouched
so the next call retries the same page, and a backend that echoes
the cursor it was given ends pagination instead of looping forever.
`refresh()` restarts from the first page and discards any fetch
still in flight from before it.

```swift
let paginator = Paginator<Post, String> { cursor in
    let response = try await api.posts(after: cursor)
    return Page(items: response.posts, nextCursor: response.nextCursor)
}

try await paginator.loadNext()              // first page
if await paginator.shouldLoadMore(nearEnd: index) {
    try await paginator.loadNext()          // next page, de-duplicated
}
try await paginator.refresh()               // pull-to-refresh
let posts = await paginator.items
```

### FormValidation

Form rules as values instead of `if` ladders in the view. A
`Validator` is an ordered set of `ValidationRule`s — required,
length, email, regex pattern, character classes, numeric ranges,
equality for confirm-password, or any custom closure — and reports
*every* failure at once, so a password field can say "too short"
and "needs a number" in one pass. `FormField` wraps a value with
its validator and the one UX rule every form needs: errors are
known from the start (to enable the submit button) but only shown
once the field is touched, then update live as the user types.

```swift
var email = FormField(
    value: "",
    validator: Validator(rules: [.required(), .email()])
)
var password = FormField(value: "", validator: .password())

// In the view: caption under the field, submit enabled state
Text(email.visibleError ?? "")
Button("Create account") { submit() }
    .disabled(!email.isValid || !password.isValid)

// On blur, and for every field on submit:
email.markTouched()
```

### StructuredLogger

Structured logging with categories instead of scattered `print`s.
One logger per feature area writes `LogRecord`s — timestamp, level,
category, message, metadata, call site — to shared destinations
(console by default, in-memory for tests and diagnostics screens,
or your own `LogDestination`). Records below the minimum level are
dropped before their message string is even built, child loggers
namespace categories (`network` → `network.retry`), base metadata
like a request ID attaches once and rides every line, and metadata
values with sensitive-looking keys (`password`, `token`,
`authorization`, …) are redacted before any destination sees them.

```swift
let log = StructuredLogger(category: "network", minimumLevel: .info)

log.info("Loaded feed", metadata: ["count": "\(items.count)"])
log.child(category: "retry").warning("Retrying", metadata: ["attempt": "2"])

let scoped = log.withMetadata(["requestID": request.id])
scoped.error("Request failed", metadata: ["status": "503"])
// 2026-12-20T07:39:36Z ERROR [network] Request failed requestID=… status=503
```


### FeatureFlags

Feature flags with local overrides, remote values, and a
deterministic percentage rollout — the kill switch and gradual
ramp every AI feature needs before it meets real users. Evaluation
order is override (debug menu / QA) → remote value (the kill
switch, no release needed) → percentage rollout → shipped default.
Rollout bucketing is a stable FNV-1a hash of flag + user ID, so the
same user always lands on the same side and raising the percentage
only ever adds users. Values are typed (`bool` / `int` / `double` /
`string`), every evaluation reports *why* it decided that way, and
overrides persist via `UserDefaults` or stay in memory for tests.

```swift
let flags = FeatureFlags(
    defaults: ["ai_summary": .bool(false), "summary_limit": .int(20)],
    overrideStore: UserDefaultsFlagOverrideStore()
)
flags.setRollout(percent: 10, forKey: "ai_summary")
if flags.isEnabled("ai_summary", userID: user.id) { ... }

// Something is wrong in production: kill it remotely, no release.
flags.setRemoteValues(["ai_summary": .bool(false)])
print(flags.evaluate("ai_summary", userID: user.id).reason) // .remote
```


### DeepLinkRouter

Typed, allowlisted routing for URLs that arrive from outside the
app — universal links, push notifications, widgets, QR codes, and
the callback URLs AI agents and automation tools hand back. A deep
link is untrusted input, so schemes and hosts outside the allowlists
never route, percent-encoding is decoded before matching (no `%2F`
smuggling a segment past a static check), and unknown URLs return
`nil` instead of guessing. Patterns are static segments, `:name`
parameters, and a trailing `*name` wildcard; when several patterns
match, the most specific wins (static > parameter > wildcard)
regardless of registration order. The same patterns serve both link
shapes — `recipin://recipes/42` and
`https://recipin.example.com/recipes/42` — and `url(for:...)`
builds links back with per-segment encoding, so a parameter value
can never change a link's structure.

```swift
let router = DeepLinkRouter(
    allowedSchemes: ["https", "recipin"],
    allowedHosts: ["recipin.example.com"]
)
router.register("recipes/:id")
router.register("recipes/new")   // static beats :id
router.register("search/*query")

if let match = router.route(url), match.pattern == "recipes/:id" {
    openRecipe(id: match.intParameter("id"))  // nil for "recipes/abc"
}

// Reverse: build a share / callback link from the same pattern.
let shareURL = router.url(
    for: "recipes/:id", parameters: ["id": "42"],
    scheme: "https", host: "recipin.example.com"
)
```


### ServerSentEvents

An incremental parser for `text/event-stream` — the wire format
every LLM token stream speaks. Network chunks never align with
event boundaries, so `SSEParser` accepts whatever arrives (mid-line,
mid-CRLF, five events at once) and returns the events that
completed. Comments/heartbeats are ignored, multi-line `data:`
joins with `\n`, `id:` carries forward for `Last-Event-ID`
reconnects, and an event with no data is never dispatched. For
OpenAI-compatible chat streams, `chatTokenDelta` extracts
`choices[0].delta.content` and `isDoneSentinel` catches the final
`[DONE]` before it reaches your JSON decoder.

```swift
var parser = SSEParser()
for try await chunk in responseBytes {
    for event in parser.feed(chunk) {
        if let token = event.chatTokenDelta { reply += token }
        if event.isDoneSentinel { break }
    }
}
```

### SSEReconnect

Token streams drop — proxies time out, phones switch networks,
servers restart mid-reply. `SSEReconnectPlanner` is the pure,
testable half of a reconnecting SSE client: feed it every event and
every disconnect, and it decides whether to reconnect, how long to
wait (exponential backoff with jitter, or the server's `retry:` hint
clamped to a ceiling), and which headers to send so the stream
resumes from `Last-Event-ID` instead of replaying. Fatal statuses
(401/403/404, and 204 — the spec's "stop reconnecting" signal) give
up immediately; 429 and 5xx retry. Your `URLSession` loop stays in
your app; the policy is unit-tested here.

```swift
var planner = SSEReconnectPlanner()
planner.observe(event)                       // tracks id + retry hint
switch planner.planReconnect(after: .networkError) {
case .reconnect(let delay, let headers):
    try await Task.sleep(for: delay)
    request.allHTTPHeaderFields = headers    // includes Last-Event-ID
    // reconnect; planner.connectionEstablished() on HTTP 200
case .giveUp:
    break
}
```


### ToolCallStream

Agent apps live on tool calls, and tool calls stream in fragments:
the first chunk carries the call `id` and function `name`, later
chunks carry a few characters of the `arguments` JSON each, and
parallel calls interleave by `index`. `ToolCallStreamAccumulator`
rebuilds each call from those fragments and reports which calls an
event touched, so the UI can show "calling `get_weather`…" before
the stream ends. `argumentsState` classifies the partial JSON —
`.incomplete` (keep waiting), `.valid` (safe to decode and run),
`.invalid` (no suffix can repair it, fail fast instead of hanging)
— and `decodeArguments(_:)` decodes into your `Decodable` type once
the arguments are complete.

```swift
var accumulator = ToolCallStreamAccumulator()
for event in parser.feed(chunk) {
    for call in accumulator.ingest(event) where call.argumentsState == .valid {
        run(call)   // name + complete arguments JSON
    }
}
```

### AgentRunTimeline

The state behind an agent HUD, as a pure value type. Events go in —
thinking started, tool call started, approval requested, step
failed, run finished — and renderable steps come out: ordered rows
with state (`running`, `waitingApproval`, `succeeded`, `failed`,
`cancelled`), per-step durations, overall `progress`, the
`activeStep`, and `stepsNeedingAttention` for the "approve from
your phone" moment. The awkward cases are handled here, not in
your view: duplicate starts from a reconnected stream are ignored,
terminal steps are immutable, finishing or cancelling a run settles
every step still in flight so nothing spins forever, and events
after the run ends cannot resurrect it. The clock is injected per
event, so tests and trace replays are deterministic, and the whole
timeline is `Codable` for exporting a run to tracing/eval tools.
Pair it with `ToolCallStreamAccumulator`: arguments `.valid` →
`.toolCallStarted`, tool returns → `.stepSucceeded`.

```swift
var timeline = AgentRunTimeline()
timeline.apply(.thinkingStarted(id: "think", title: "Planning"))
timeline.apply(.toolCallStarted(id: "call_1", name: "get_weather",
                                title: "Checking weather"))
timeline.apply(.approvalRequested(id: "appr", title: "Send the email?"))

timeline.needsAttention        // true — badge the app icon
timeline.progress              // 0.33
timeline.apply(.approvalResolved(id: "appr", approved: true))
timeline.apply(.runFinished)
timeline.slowestStep?.title    // where the time actually went
```


### LLMUsageTracker

LLM cost accounting on-device, before the invoice arrives. Feed it
the usage object from every response — input, output, and cached
input tokens (priced at the provider's discounted rate, since cached
tokens are a subset of input) — and it keeps per-model totals, a
running bill against an optional budget, and one-shot alerts at the
budget fractions you choose (50%, 80%, 100% by default; each fires
once per period, never repeatedly). A model with no pricing entry
still counts its tokens, but its cost stays `nil` and is reported in
`unpricedCallCount` instead of silently costing zero. Malformed
usage (negative counts, cached > input) clamps instead of producing
a negative bill, `projectedMonthlyCost` refuses to forecast from
less than a day of history, and the whole tracker is `Codable` so
you can persist it wherever you like. Gateways do this server-side;
apps that call providers directly — or let users bring their own
key — need the same accounting in the app.

```swift
var tracker = LLMUsageTracker(
    pricing: ["big-model": ModelPricing(inputPerMillion: 3,
                                        outputPerMillion: 15,
                                        cachedInputPerMillion: 0.3)],
    budget: 10   // USD for the period
)

let result = tracker.record(
    model: "big-model",
    usage: TokenUsage(inputTokens: 12_400, outputTokens: 860,
                      cachedInputTokens: 9_000)
)
result.crossedThresholds   // [0.8] the first time you pass 80%
tracker.summariesByModel   // where the money went, priciest first
tracker.budgetRemaining    // stop, warn, or downgrade the model
```


### AgentMemory

Durable, searchable memory for an on-device agent. Agent tooling
keeps session history server-side; an app running its agent locally
needs the same recall without a round trip — or a database.
`AgentMemory` is a pure, `Codable` value type: facts go in with
tags and an importance score, `recall` ranks them by token overlap
× importance × recency decay (with a floor, so a critical old fact
still outranks fresh trivia) and reports *why* each memory ranked.
Remembering the same fact merges instead of duplicating, entries
can expire (`ttl` — one-time codes should not live forever),
capacity eviction drops old unimportant never-recalled entries
first, and `forget(tag:)` makes "forget my health data" one call.
`contextBlock` renders the winners as a prompt-ready bullet list
capped by characters, whole bullets only, so memory can never blow
the context window.

```swift
var memory = AgentMemory(capacity: 500)
memory.remember("User prefers SwiftUI over UIKit",
                tags: ["swift"], importance: 0.8)
memory.remember("One-time code is 1234", ttl: 300)  // expires

let block = memory.contextBlock(for: "build the settings screen in SwiftUI")
// Relevant memories:
// - User prefers SwiftUI over UIKit

memory.forget(tag: "health")   // one call, gone
```


### StructuredOutputValidator

Schema-checks what an LLM actually returned, on-device, before it
reaches your models. Models wrap JSON in ```` ```json ```` fences and
prose, send `"42"` where a number belongs, invent fields, and drop
required ones — `StructuredOutputValidator` extracts the JSON,
parses it strictly (booleans are never numbers, unlike
`JSONSerialization`'s `NSNumber` bridging), and reports *every*
schema violation with a JSONPath-style location (`$.tags[1]`), so
one repair prompt can fix them all. Schemas are plain Swift values:
objects with required/additional-property rules, string length and
pattern, numeric ranges, integers, arrays, string enums, and
nullable fields.

```swift
let validator = StructuredOutputValidator(schema: .object(
    properties: [
        "title": .string(minLength: 1, maxLength: 80),
        "servings": .integer(minimum: 1, maximum: 24),
        "difficulty": .oneOf(["easy", "medium", "hard"]),
        "tags": .array(items: .string(), maxCount: 5),
    ],
    required: ["title", "servings", "difficulty"],
    additionalProperties: false
))

let result = validator.validate(reply: modelReply)  // fences/prose OK
if result.isValid {
    let title = result.value?["title"]?.stringValue
} else {
    // Send result.repairPrompt back: "- $.servings: value 99.0 exceeds…"
}
```

### DocumentRetriever (on-device RAG)

Chunking, vector search, and citation-ready context assembly for
answering questions over the user's own documents — no server, no
database, no dependency. `TextChunker` splits documents at
paragraph/sentence boundaries with overlap, so a fact straddling a
boundary stays whole in at least one chunk. `VectorIndex` is a
pure `Codable` value type: bring embedding vectors from Core ML, a
local model, or an API, and ranking stays on-device — cosine top-k
with a relevance floor, plus MMR re-ranking (`searchDiverse`) so
the prompt gets diverse evidence instead of five near-duplicates
of the same paragraph. `contextBlock` renders hits as numbered
citations capped by characters, whole chunks only, and maps each
number back to its chunk for a sources UI.

```swift
let chunker = TextChunker(maxCharacters: 1_200, overlapCharacters: 200)
var index = VectorIndex(dimension: 384)

for chunk in chunker.chunks(documentID: "notes.md", text: documentText) {
    try index.upsert(EmbeddedChunk(chunk: chunk,
                                   vector: try await embed(chunk.text)))
}

let hits = try index.searchDiverse(query: try await embed(question),
                                   topK: 5, minimumScore: 0.35)
let (evidence, citations) = index.contextBlock(hits: hits)
// [1] (notes.md) …   →  citations[1] == "notes.md#3"
```

### AgentSkills

Reusable instruction packs for an on-device agent — the `SKILL.md`
idea behind the agent-skills wave, in Swift. A skill is two-tier:
`name` + `description` form the cheap catalog a model can always
see (`catalogBlock`), the full body loads only when `select` picks
the skill for a request. Selection is explainable — a trigger
phrase found verbatim beats word overlap with the description,
ties break by name so prompt caching stays stable — and respects
a character budget by skipping whole skills, never half-loading
one. `AgentSkill.parse` reads `SKILL.md`-shaped files (frontmatter
`name`/`description`/`triggers`/`allowed-tools`, then the markdown
body; unknown keys ignored, broken files refused at import), and
the registry is a pure `Codable` value type.

```swift
var registry = SkillRegistry()
try registry.register(try AgentSkill.parse(markdown: skillFileText))

systemPrompt += registry.catalogBlock()          // cheap: names + one-liners
let block = registry.promptBlock(for: userRequest,
                                 maxSkills: 3, maxCharacters: 6_000)
// "## Skill: code-review\n…" — only the skills this request needs
```

### PromptGuard

Redacts secrets and PII from text on-device, before it reaches an
LLM provider, an analytics pipeline, or a log file. Users paste
API keys, JWTs, card numbers and private keys into AI chats;
`PromptGuard` catches the shapes credentials actually take —
provider key prefixes (`sk-…`, `ghp_…`, `AKIA…`, `AIza…`,
`xoxb-…`), `Bearer …` tokens, JWTs, PEM private-key blocks,
`password = …` assignments (label kept, value dropped), passwords
embedded in URLs — plus emails and card numbers that pass the
Luhn checksum, so order numbers and dates are not redacted by
mistake. Overlapping matches resolve to one finding (a JWT inside
`Bearer …` counts once), findings carry character offsets and
rule ids but never the secret itself, so they are safe to log,
and custom rules are plain regex values — a broken pattern is
skipped, not a crash. Pattern-based defence in depth, not a
guarantee; pair it with `StructuredLogger` for values you already
know are sensitive.

```swift
let guardrail = PromptGuard()
let result = guardrail.redact(userMessage)
sendToModel(result.text)               // secrets already gone
if !result.isClean {
    showBanner("Removed \(result.findings.count) sensitive item(s).")
    // result.countsByRule == ["api-key": 1, "email": 2]
}

// Or keep the last four so the user recognises the card:
PromptGuard(replacement: .maskedKeepingLast4)
    .redact("card 4242-4242-4242-4242").text   // "card ••••4242"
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
- [x] Image downloader with AsyncCache backing
- [x] Pagination helper for list endpoints
- [x] Form validation rules
- [x] Structured logger with categories
- [x] Feature flags with local overrides, remote kill switch, and percentage rollout
- [x] Deep-link router with scheme/host allowlists and typed parameters
- [ ] SwiftUI empty-state and toast components
- [x] Server-sent-events parser for LLM token streams
- [x] Reconnecting SSE planner with `Last-Event-ID` resume and backoff
- [x] LLM tool-call stream accumulator (partial JSON arguments)
- [x] Agent run timeline (tool-call states, approvals, durations)
- [x] LLM usage/cost tracker (tokens per model, cached-input pricing, budget alerts)
- [x] Agent memory (searchable on-device recall, importance + recency ranking, TTL, forget-by-tag)
- [x] Structured-output validator (schema-checked JSON from model replies, fence/prose extraction, repair-prompt issues)
- [x] On-device RAG retriever (boundary-aware chunking with overlap, cosine vector index, MMR diversity, numbered citations)
- [x] Agent skills registry (`SKILL.md` parsing, cheap catalog tier, trigger/word-overlap selection within a character budget)
- [x] Prompt guardrail (on-device secret/PII redaction before text reaches an LLM: provider keys, JWTs, PEM blocks, Luhn-checked cards, custom rules)

## License

MIT

## Connect

- Instagram: [@iswiftcode](https://www.instagram.com/iswiftcode) — Swift & SwiftUI tips
- LinkedIn: [Omid Zaheri](https://www.linkedin.com/in/omidzaheri/)
- X: [@zaheri_omid](https://x.com/zaheri_omid)
- TikTok: [@iswiftcode](https://www.tiktok.com/@iswiftcode)
- YouTube: [@iswiftcode](https://www.youtube.com/@iswiftcode)
- Website: [omidzaheri.ir](https://omidzaheri.ir/)
