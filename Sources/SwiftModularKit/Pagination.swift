import Foundation

/// One page of a paginated list, as returned by a ``Paginator`` fetch.
///
/// `nextCursor` is whatever the backend uses to address the following
/// page — a page number, an opaque token, a last-seen ID — or `nil`
/// when this is the final page.
public struct Page<Item: Sendable, Cursor: Sendable>: Sendable {
    public let items: [Item]
    public let nextCursor: Cursor?

    public init(items: [Item], nextCursor: Cursor?) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// Cursor-based pagination for list endpoints, without the usual
/// pile of `isLoading` / `hasMore` / `currentPage` flags in the view.
///
/// The fetch closure receives the cursor for the page to load (`nil`
/// for the first page) and returns that page plus the cursor for the
/// next one. Everything else is handled here:
///
/// - Concurrent `loadNext()` calls coalesce into one fetch, so a
///   list that asks twice (scroll handler + `onAppear`) still makes
///   one network call, and every caller gets the appended items.
/// - Items are de-duplicated by `id`, so overlapping pages — new
///   content pushing the window while the user scrolls — never show
///   a row twice.
/// - A failed fetch changes nothing: items and cursor stay put, and
///   the next `loadNext()` retries the same page.
/// - A page that hands back the cursor it was fetched with ends
///   pagination instead of looping on the same page forever.
/// - `refresh()` starts over from the first page; a fetch still in
///   flight from before the refresh is discarded when it lands, so
///   stale pages never append to the fresh list.
///
/// ```swift
/// let paginator = Paginator<Post, String> { cursor in
///     let response = try await api.posts(after: cursor)
///     return Page(items: response.posts, nextCursor: response.nextCursor)
/// }
///
/// try await paginator.loadNext()          // first page
/// if await paginator.shouldLoadMore(nearEnd: index) {
///     try await paginator.loadNext()      // next page, de-duplicated
/// }
/// try await paginator.refresh()           // pull-to-refresh
/// ```
public actor Paginator<Item: Identifiable & Sendable, Cursor: Equatable & Sendable>
where Item.ID: Hashable {
    /// Fetches one page. `nil` cursor means the first page.
    public typealias Fetch = @Sendable (Cursor?) async throws -> Page<Item, Cursor>

    private struct InFlight {
        let id: UUID
        let task: Task<[Item], Error>
    }

    private let fetch: Fetch
    private var nextCursor: Cursor?
    private var inFlight: InFlight?
    /// Bumped by `refresh()`/`reset()` so a fetch that started before
    /// them can tell its page no longer belongs to the current list.
    private var generation = 0

    /// Every item loaded so far, in page order, de-duplicated by `id`.
    public private(set) var items: [Item] = []
    /// Whether another page may exist. `false` once a page arrives
    /// with no next cursor (or with the cursor it was fetched by).
    public private(set) var hasMore = true

    public init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    /// Whether a page fetch is currently in flight.
    public var isLoading: Bool { inFlight != nil }

    /// Loads the next page and returns the items it actually
    /// appended (after de-duplication). Returns `[]` without
    /// fetching when pagination has ended. Concurrent calls share
    /// one fetch and all return the same appended items.
    @discardableResult
    public func loadNext() async throws -> [Item] {
        if let inFlight {
            return try await inFlight.task.value
        }
        guard hasMore else { return [] }

        let cursor = nextCursor
        let generation = self.generation
        let task = Task {
            try await self.performLoad(cursor: cursor, generation: generation)
        }
        let id = UUID()
        inFlight = InFlight(id: id, task: task)

        do {
            let appended = try await task.value
            if inFlight?.id == id {
                inFlight = nil
            }
            return appended
        } catch {
            if inFlight?.id == id {
                inFlight = nil
            }
            throw error
        }
    }

    /// Discards the current list and loads the first page again.
    /// A fetch still in flight is not cancelled, but its page is
    /// thrown away when it arrives instead of appending to the
    /// refreshed list.
    @discardableResult
    public func refresh() async throws -> [Item] {
        reset()
        return try await loadNext()
    }

    /// Clears items and cursor without fetching, e.g. when the
    /// underlying query (search text, filter) changes.
    public func reset() {
        generation += 1
        items = []
        nextCursor = nil
        hasMore = true
        inFlight = nil
    }

    /// Loads pages until pagination ends or `maxPages` pages have
    /// been fetched, whichever comes first, and returns everything
    /// appended along the way. The cap keeps a backend that always
    /// returns a next cursor from turning into an endless loop.
    @discardableResult
    public func loadAll(maxPages: Int = 100) async throws -> [Item] {
        var appended: [Item] = []
        var pages = 0
        while hasMore && pages < maxPages {
            appended.append(contentsOf: try await loadNext())
            pages += 1
        }
        return appended
    }

    /// Whether a list showing `items` should ask for the next page
    /// when the row at `index` appears: close enough to the end,
    /// more pages exist, and no fetch is already running.
    public func shouldLoadMore(nearEnd index: Int, threshold: Int = 5) -> Bool {
        hasMore && inFlight == nil && index >= items.count - threshold
    }

    private func performLoad(
        cursor: Cursor?,
        generation: Int
    ) async throws -> [Item] {
        let page = try await fetch(cursor)
        // A refresh/reset happened while fetching: this page belongs
        // to the old list, so drop it instead of appending.
        guard generation == self.generation else { return [] }

        var seen = Set(items.map(\.id))
        var fresh: [Item] = []
        for item in page.items where seen.insert(item.id).inserted {
            fresh.append(item)
        }
        items.append(contentsOf: fresh)

        if let next = page.nextCursor, next != cursor {
            nextCursor = next
            hasMore = true
        } else {
            // No next cursor, or the backend echoed the cursor we
            // just used — either way there is no next page to ask
            // for without repeating ourselves.
            nextCursor = nil
            hasMore = false
        }
        return fresh
    }
}
