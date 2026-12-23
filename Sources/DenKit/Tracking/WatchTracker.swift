import Foundation

/// Which external watch-tracker a provider talks to (TRACK-01). SIMKL is the only one Den ships; the sync,
/// outbox and journal code is written for any number of trackers, so the id is an open string rather than
/// a closed enum. A persisted id Den no longer knows (an old outbox's `deliveredTo`) decodes to a tracker
/// nothing is owed to, which is harmless.
public struct TrackerID: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let simkl = TrackerID(rawValue: "simkl")
    /// Every tracker Den can connect.
    public static let allCases: [TrackerID] = [.simkl]
}

/// A title (or episode) a tracker can scrobble / mark / list. Keyed on the tmdb `MediaIdentifier` the
/// trackers resolve by; `season`/`episode` anchor an episode under its show (used from P1b on).
public struct TrackedItem: Sendable, Equatable {
    public let id: MediaIdentifier
    public let season: Int?
    public let episode: Int?
    public init(id: MediaIdentifier, season: Int? = nil, episode: Int? = nil) {
        self.id = id
        self.season = season
        self.episode = episode
    }
}

/// A watched movie/episode, with when it was watched (TRACK-01 P3/P4). `watchedAt` is explicit because
/// tracker history is *additive* — sending it prevents duplicate history rows on re-push.
public struct WatchedMark: Sendable, Equatable {
    public let item: TrackedItem
    public let watchedAt: Date
    public init(item: TrackedItem, watchedAt: Date) {
        self.item = item
        self.watchedAt = watchedAt
    }
}

/// The lists Den syncs. v1 = the watchlist; the tracker's other statuses map onto this later.
public enum ListKind: String, Sendable, CaseIterable { case watchlist }

/// A pulled watchlist item + when it was added to the tracker's list, so a full pull
/// materializes the watchlist in true chronological order instead of collapsing everything to "added now".
/// `addedAt` is the epoch sentinel when the tracker exposes no per-item time (SIMKL).
public struct WatchlistEntry: Sendable, Equatable {
    public let id: MediaIdentifier
    public let addedAt: Date
    public init(id: MediaIdentifier, addedAt: Date) {
        self.id = id
        self.addedAt = addedAt
    }
}

/// A watchlist add or removal to push to a tracker (TRACK-01 P3).
public struct ListChange: Sendable, Equatable {
    public let id: MediaIdentifier
    public let kind: ListKind
    public let added: Bool   // true = add, false = remove
    public init(id: MediaIdentifier, kind: ListKind = .watchlist, added: Bool) {
        self.id = id
        self.kind = kind
        self.added = added
    }
}

/// A star rating to push (TRACK-01 P5). `rating` is 1…10 (SIMKL's scale) or nil to clear it.
public struct RatingChange: Sendable, Equatable {
    public let id: MediaIdentifier
    public let rating: Int?   // nil = remove the rating
    public let ratedAt: Date
    public init(id: MediaIdentifier, rating: Int?, ratedAt: Date) {
        self.id = id
        self.rating = rating
        self.ratedAt = ratedAt
    }
}

/// One external watch-tracker (SIMKL) — the per-provider data-ops seam (TRACK-01). Pure over
/// injected HTTP + a live token accessor so it stays headless-testable; connect/isConnected live on the
/// app-layer account object, not here.
///
/// **Fan-out write / union read.** Every method self-gates to a no-op when the provider isn't connected
/// and is best-effort (`try?`-internal) so a tracker being down never blocks playback or the library.
public protocol WatchTracker: Sendable {
    var id: TrackerID { get }
    var isConnected: Bool { get }
    var deliveryIdentity: String? { get }
    /// Stable provider user id for Library v3. Unlike `deliveryIdentity`, this must never be derived from a
    /// credential; nil keeps the ready build from claiming it can hand the account over.
    var libraryAccountID: String? { get }
    func journalSnapshot() async throws -> TrackerJournalSnapshot

    /// Whether this tracker is refusing the CREDENTIAL itself right now — a 401/403 that answers every call
    /// the same way — as opposed to being unreachable.
    ///
    /// The two must not be confused. An outage is temporary, so its queued writes are retained until it
    /// answers; a refused credential goes on refusing for as long as the key stays bad, and counting it as
    /// still owed means nothing in the queue can ever complete.
    func refusesCredential() async -> Bool

    /// Whether the tracker is connected AND reachable right now (a cheap authenticated round-trip). Used to
    /// gate the delta watermark: only advance it when a pull could actually have seen the server, so a
    /// failed/offline pull doesn't skip its window. `false` when disconnected or the request failed.
    func reachable() async -> Bool

    /// Emit a playback event to this tracker.
    func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async

    /// Push locally-watched items to the tracker's history. Caller passes **user-origin marks only**
    /// (never re-push a pulled mark — the provenance/echo guard lives in `WatchSync`). Returns whether the
    /// change was **delivered** — `true` if it reached the tracker *or* the provider isn't connected
    /// (nothing to deliver); `false` only on a real send failure, so the outbox knows to retry. Every op is
    /// idempotent (history dedupes by `watched_at`; add/remove/ratings are set-semantics), so a retry
    /// that re-sends to a tracker that already got it is harmless.
    @discardableResult func pushWatched(_ marks: [WatchedMark]) async -> Bool

    /// Remove items from the tracker's watched history — mirrors a local un-watch so a later full pull
    /// doesn't resurrect the title (`/sync/history/remove`). User-origin only, like `pushWatched`.
    @discardableResult func pushUnwatched(_ items: [TrackedItem]) async -> Bool

    /// Push a batch of watchlist add/removes.
    @discardableResult func pushList(_ changes: [ListChange]) async -> Bool

    /// Push a batch of rating changes (P5).
    @discardableResult func pushRatings(_ changes: [RatingChange]) async -> Bool

    /// Pull the tracker's watched **movies** since `since` (nil = full, at connect).
    func pullWatchedMovies(since: Date?) async -> [WatchedMark]

    /// Pull the tracker's watched **episodes** (each `WatchedMark` carries its show id + season/episode).
    /// P4b — a provider without per-episode data returns [].
    func pullWatchedEpisodes(since: Date?) async -> [WatchedMark]

    /// Pull whole **shows** the tracker marks watched/completed at the series level (each `WatchedMark`
    /// carries a `.tv` id, no season/episode). SIMKL has a show-level `completed` status; a provider whose
    /// watched state is only per-episode (covered by `pullWatchedEpisodes`) returns [].
    func pullWatchedShows(since: Date?) async -> [WatchedMark]

    /// Pull the tracker's watchlist (nil `since` = full, at connect), each with its added-at time for order.
    func pullWatchlist(since: Date?) async -> [WatchlistEntry]

    /// Pull the tracker's ratings (movies + shows) since `since` (nil = full, at connect) — the two-way
    /// half of P5, so a love/like/dislike set on SIMKL comes back as a local reaction.
    func pullRatings(since: Date?) async -> [RatingChange]

    /// Whether a pull ERRORED since this was last called, and clears the flag.
    ///
    /// The caller must not advance a tracker's delta watermark when it failed. Reachability is probed BEFORE
    /// the pull, so a tracker that was up at probe time but failed mid-pull would otherwise have its window
    /// marked done. For an activities-gated tracker (SIMKL skips a fetch when the category's last-modified is
    /// `<= since`) that is permanent: the missed change is never fetched again.
    func consumePullFailure() async -> Bool

    /// Whether the last `pullWatchlist` enumerated the tracker's **entire** list, and clears the flag.
    ///
    /// Only a complete enumeration can testify that a title is gone. A delta, a short-circuited fetch or a
    /// failure all return fewer entries for reasons that have nothing to do with the user removing anything —
    /// so treating those as authoritative would delete the library. See `WatchlistReconciler`.
    func consumeWatchlistWasComplete() async -> Bool

    /// The latest moment the tracker asked to be left alone until — a 429's `Retry-After` — since this was
    /// last called, and clears it. nil when it asked for nothing. The outbox schedules the retry of the work
    /// that drew the 429 no earlier than this.
    func consumeRetryAfter() async -> Date?
}

/// Default no-ops so a provider can adopt the ops incrementally; a real conformer overrides each.
public extension WatchTracker {
    var isConnected: Bool { true }
    var deliveryIdentity: String? { isConnected ? id.rawValue : nil }
    var libraryAccountID: String? { deliveryIdentity }
    func journalSnapshot() async throws -> TrackerJournalSnapshot { throw LibraryStoreError() }
    func reachable() async -> Bool { false }
    func refusesCredential() async -> Bool { false }
    func pushWatched(_ marks: [WatchedMark]) async -> Bool { true }
    func pushUnwatched(_ items: [TrackedItem]) async -> Bool { true }
    func pushList(_ changes: [ListChange]) async -> Bool { true }
    func pushRatings(_ changes: [RatingChange]) async -> Bool { true }
    func pullWatchedMovies(since: Date?) async -> [WatchedMark] { [] }
    func pullWatchedEpisodes(since: Date?) async -> [WatchedMark] { [] }
    func pullWatchedShows(since: Date?) async -> [WatchedMark] { [] }
    func pullWatchlist(since: Date?) async -> [WatchlistEntry] { [] }
    func consumePullFailure() async -> Bool { false }
    func consumeWatchlistWasComplete() async -> Bool { false }
    func consumeRetryAfter() async -> Date? { nil }
    func pullRatings(since: Date?) async -> [RatingChange] { [] }
    func pullWatchlist(since: Date?) async -> [MediaIdentifier] { [] }
}

/// A one-shot boolean shared across copies of a value-type tracker (pull-errored, list-was-complete, …).
///
/// Trackers are `struct`s passed around by value, so the flag has to live behind a reference — otherwise the
/// copy that recorded the failure isn't the copy the caller asks. Reading clears it: the caller consumes the
/// signal exactly once per sync cycle, when deciding whether to advance that tracker's watermark.
public final class SyncFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false

    public init() {}

    public func set() {
        lock.lock(); defer { lock.unlock() }
        failed = true
    }

    /// Returns whether a failure was recorded, and clears it.
    public func consume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { failed = false }
        return failed
    }
}

/// When a tracker was told to come back, shared across copies of a value-type tracker as `SyncFlag` is.
/// Reading clears it, so a window reaches the retry of the work that drew it and nothing after.
public final class RetryHint: @unchecked Sendable {
    private let lock = NSLock()
    private var until: Date?

    public init() {}

    /// Remember a 429's wait of `seconds` from now — `RetryPolicy.defaultThrottle` when the server named
    /// none. A later moment wins over an earlier one.
    public func note(seconds: TimeInterval?) {
        let date = Date().addingTimeInterval(seconds ?? RetryPolicy.defaultThrottle)
        lock.lock(); defer { lock.unlock() }
        until = Swift.max(until ?? date, date)
    }

    /// The latest moment noted since the last call, and clears it.
    public func consume() -> Date? {
        lock.lock(); defer { lock.unlock() }
        defer { until = nil }
        return until
    }
}
