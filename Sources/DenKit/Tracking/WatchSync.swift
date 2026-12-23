import Foundation

/// One foreground pull, assembled from one authoritative journal snapshot per connected tracker.
///
/// A provider appears in exactly one of `successfulTrackers` or `failedTrackers`. Only the former may advance
/// its delta watermark. Failed providers still contribute an incomplete watchlist snapshot so their persisted
/// removal baseline is left untouched.
public struct TrackerPullResult: Sendable {
    public let watchedMovies: [WatchedMark]
    public let watchedShows: [WatchedMark]
    public let watchedEpisodes: [WatchedMark]
    public let watchlist: [WatchlistEntry]
    public let watchlistSnapshots: [WatchlistReconciler.Snapshot]
    public let ratings: [RatingChange]
    public let successfulTrackers: Set<TrackerID>
    public let failedTrackers: Set<TrackerID>

    public static let empty = TrackerPullResult(
        watchedMovies: [], watchedShows: [], watchedEpisodes: [], watchlist: [], watchlistSnapshots: [],
        ratings: [], successfulTrackers: [], failedTrackers: [])
}

private enum TrackerSnapshotOutcome: Sendable {
    case success(TrackerID, TrackerJournalSnapshot)
    case failure(TrackerID, String)
}

private struct IndexedTrackerSnapshotOutcome: Sendable {
    let index: Int
    let outcome: TrackerSnapshotOutcome
}

private struct TrackerSnapshotAccumulator {
    private var movies: [MediaIdentifier: WatchedMark] = [:]
    private var shows: [MediaIdentifier: WatchedMark] = [:]
    private var episodes: [String: WatchedMark] = [:]
    private var listed: [MediaIdentifier: WatchlistEntry] = [:]
    private var ratings: [MediaIdentifier: RatingChange] = [:]
    private var successful = Set<TrackerID>()
    private var failed = Set<TrackerID>()
    private var watchlistSnapshots: [WatchlistReconciler.Snapshot] = []

    mutating func include(_ outcome: TrackerSnapshotOutcome) {
        switch outcome {
        case .success(let id, let snapshot):
            successful.insert(id)
            watchlistSnapshots.append(.init(
                tracker: id, entries: Set(snapshot.watchlist.map(\.id)), isComplete: true))
            include(snapshot)
        case .failure(let id, let reason):
            failed.insert(id)
            watchlistSnapshots.append(.init(tracker: id, entries: [], isComplete: false))
            DenLog.shared.error(
                .library, "tracker snapshot failed for \(id.rawValue) — its watermark is held back: \(reason)")
        }
    }

    private mutating func include(_ snapshot: TrackerJournalSnapshot) {
        for mark in snapshot.watched { include(mark) }
        for entry in snapshot.watchlist {
            if let existing = listed[entry.id],
               WatchSync.firstWatchRank(existing.addedAt) <= WatchSync.firstWatchRank(entry.addedAt) { continue }
            listed[entry.id] = entry
        }
        for change in snapshot.ratings
        where ratings[change.id]?.ratedAt ?? .distantPast < change.ratedAt {
            ratings[change.id] = change
        }
    }

    private mutating func include(_ mark: WatchedMark) {
        if let season = mark.item.season, let episode = mark.item.episode {
            let key = "\(mark.item.id.id.rawValue):\(season):\(episode)"
            Self.replaceFirstWatch(in: &episodes, key: key, with: mark)
        } else if mark.item.id.mediaType == .movie {
            Self.replaceFirstWatch(in: &movies, key: mark.item.id, with: mark)
        } else if mark.item.season == nil, mark.item.episode == nil {
            Self.replaceFirstWatch(in: &shows, key: mark.item.id, with: mark)
        }
    }

    private static func replaceFirstWatch<Key: Hashable>(
        in values: inout [Key: WatchedMark], key: Key, with mark: WatchedMark
    ) {
        if let existing = values[key],
           WatchSync.firstWatchRank(existing.watchedAt) <= WatchSync.firstWatchRank(mark.watchedAt) { return }
        values[key] = mark
    }

    var result: TrackerPullResult {
        TrackerPullResult(
            watchedMovies: Array(movies.values), watchedShows: Array(shows.values),
            watchedEpisodes: Array(episodes.values), watchlist: Array(listed.values),
            watchlistSnapshots: watchlistSnapshots, ratings: Array(ratings.values),
            successfulTrackers: successful, failedTrackers: failed)
    }
}

/// The single facade the app calls for watch-tracking (TRACK-01). Holds the connected `WatchTracker`s and
/// fans writes out to all of them — the player and library never talk to a tracker directly. Adding a
/// tracker later is one new `WatchTracker` conformer; call sites don't change.
///
/// **Writes fan out** to every tracker (each self-gates + is best-effort, so a down provider never blocks).
/// **Reads union** across trackers (deduped). The *provenance/echo guard* — pushing only user-origin marks
/// and not re-pushing pulled ones — lives in the caller (the library applies a pull silently, without
/// pushing back); this facade is a pure fan-out/union.
public struct WatchSync: Sendable {
    private let trackers: [any WatchTracker]
    public init(_ trackers: [any WatchTracker]) { self.trackers = trackers }

    public var isEmpty: Bool { trackers.isEmpty }

    /// Whether any tracker can take a write now.
    public var anyConnected: Bool { trackers.contains { $0.isConnected } }

    /// Fetch every connected provider once, concurrently, then derive every foreground-sync category from
    /// those snapshots. `journalSnapshot` is authoritative by contract: an endpoint failure throws instead of
    /// returning a partial/empty category, so a successful result proves both reachability and completeness.
    public func pullSnapshots() async -> TrackerPullResult {
        var accumulator = TrackerSnapshotAccumulator()
        for outcome in await snapshotOutcomes() { accumulator.include(outcome) }
        return accumulator.result
    }

    private func snapshotOutcomes() async -> [TrackerSnapshotOutcome] {
        await withTaskGroup(of: IndexedTrackerSnapshotOutcome.self) { group in
            for (index, tracker) in trackers.enumerated() where tracker.isConnected {
                group.addTask {
                    let identity = tracker.deliveryIdentity
                    do {
                        let snapshot = try await tracker.journalSnapshot()
                        guard tracker.deliveryIdentity == identity else {
                            return IndexedTrackerSnapshotOutcome(
                                index: index,
                                outcome: .failure(tracker.id, "account changed while its snapshot was in flight"))
                        }
                        return IndexedTrackerSnapshotOutcome(
                            index: index, outcome: .success(tracker.id, snapshot))
                    } catch {
                        return IndexedTrackerSnapshotOutcome(
                            index: index, outcome: .failure(tracker.id, String(describing: error)))
                    }
                }
            }
            var outcomes: [IndexedTrackerSnapshotOutcome] = []
            for await outcome in group { outcomes.append(outcome) }
            return outcomes.sorted { $0.index < $1.index }.map(\.outcome)
        }
    }

    /// Whether **any** connected tracker responded to a cheap probe — the signal for advancing the delta
    /// watermark only after a pull that actually reached a server (else a failed/offline pull would skip
    /// its window). Probes concurrently.
    public func reachable() async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for tracker in trackers { group.addTask { await tracker.reachable() } }
            for await ok in group where ok { group.cancelAll(); return true }
            return false
        }
    }

    /// **Which** trackers responded — so the caller advances a PER-TRACKER watermark only for the ones that
    /// actually answered. A single global "any reachable" cursor would advance past a down tracker's window
    /// whenever a *different* tracker was up (one tracker's delta lost while another is fine). Probes concurrently.
    public func reachableTrackers() async -> Set<TrackerID> {
        await withTaskGroup(of: TrackerID?.self) { group in
            for tracker in trackers { group.addTask { await tracker.reachable() ? tracker.id : nil } }
            var reachable = Set<TrackerID>()
            for await id in group { if let id { reachable.insert(id) } }
            return reachable
        }
    }

    /// Which trackers are refusing the credential right now — see `WatchTracker.refusesCredential`. The outbox
    /// stops owing these queued writes, so one dead app registration can't freeze the whole backlog. Probes
    /// concurrently.
    public func refusingTrackers() async -> Set<TrackerID> {
        await withTaskGroup(of: TrackerID?.self) { group in
            for tracker in trackers { group.addTask { await tracker.refusesCredential() ? tracker.id : nil } }
            var refusing = Set<TrackerID>()
            for await id in group { if let id { refusing.insert(id) } }
            return refusing
        }
    }

    /// A `Scrobbling` bound to one title that fans each start/pause/stop out to every tracker. Handed to the
    /// player, which drives it on playback events; each tracker self-gates when its provider isn't connected.
    public func scrobbler(for id: MediaIdentifier, season: Int? = nil, episode: Int? = nil) -> any Scrobbling {
        FanoutScrobbler(item: TrackedItem(id: id, season: season, episode: episode), trackers: trackers)
    }

    // MARK: - Fan-out writes (P3 / P5) — user-origin only; call from user actions, not from a pull.

    /// Each returns whether **every** connected tracker delivered — `false` means at least one real send
    /// failed and the caller (the outbox) should retry. A tracker that isn't connected reports delivered.

    /// Every tracker this facade fans out to.
    public var trackerIDs: Set<TrackerID> { Set(trackers.map(\.id)) }
    public var deliveryIdentities: [String: String] {
        Dictionary(uniqueKeysWithValues: trackers.compactMap { tracker in tracker.deliveryIdentity.map { (tracker.id.rawValue, $0) } })
    }
    public var libraryAccounts: [String: String] {
        Dictionary(uniqueKeysWithValues: trackers.compactMap { tracker in
            guard tracker.isConnected else { return nil }
            return tracker.libraryAccountID.map { (tracker.id.rawValue, $0) }
        })
    }

    /// The latest moment any tracker asked to be left alone until since this was last called, clearing each —
    /// see `WatchTracker.consumeRetryAfter`.
    public func consumeRetryAfter() async -> Date? {
        var latest: Date?
        for tracker in trackers {
            if let until = await tracker.consumeRetryAfter() { latest = Swift.max(latest ?? until, until) }
        }
        return latest
    }

    /// Journal deliveries distinguish absent/disconnected/error from actual acknowledgement, per item.
    public func deliverJournal(_ batch: [PendingPush],
                               current: @Sendable (PendingPush) async -> Bool,
                               acknowledge: @Sendable (Set<String>, TrackerID, [String: Int]) async -> Void) async -> [String: Set<TrackerID>] {
        var result: [String: Set<TrackerID>] = [:]
        for tracker in trackers where tracker.isConnected {
            // Read once per batch, not per push: it is a Keychain read of the tracker's credential.
            let identity = tracker.deliveryIdentity
            let owed = batch.filter { !$0.deliveredIDs.contains(tracker.id) && $0.accounts?[tracker.id.rawValue] == identity }
            guard !owed.isEmpty else { continue }
            let accepted = await tracker.deliverJournal(owed, current: current)
            await acknowledge(accepted.ids, tracker.id, accepted.remoteRatings)
            for id in accepted.ids { result[id, default: []].insert(tracker.id) }
        }
        return result
    }

    /// Send a write to the trackers that haven't already taken it, returning everything that holds it now.
    /// A tracker that isn't connected reports delivered — there is nothing to send it — so it never keeps a
    /// push alive. Per-tracker rather than all-or-nothing because one refusing tracker must not retain a
    /// batch the others already accepted: that is how one account answering 403 to every call left every
    /// other tracker's write queued, re-sent on each drain, and counted as undelivered forever.
    public func fanOut(skipping delivered: Set<TrackerID>, requireConnection: Bool = false,
                       _ send: (any WatchTracker) async -> Bool) async -> Set<TrackerID> {
        var done = delivered
        for tracker in trackers where !delivered.contains(tracker.id) {
            if requireConnection && !tracker.isConnected { continue }
            if await send(tracker) { done.insert(tracker.id) }
        }
        return done
    }

    @discardableResult
    public func markWatched(_ marks: [WatchedMark]) async -> Bool {
        guard !marks.isEmpty else { return true }
        var delivered = true
        for tracker in trackers where !(await tracker.pushWatched(marks)) { delivered = false }
        return delivered
    }

    @discardableResult
    public func markUnwatched(_ items: [TrackedItem]) async -> Bool {
        guard !items.isEmpty else { return true }
        var delivered = true
        for tracker in trackers where !(await tracker.pushUnwatched(items)) { delivered = false }
        return delivered
    }

    @discardableResult
    public func pushList(_ changes: [ListChange]) async -> Bool {
        guard !changes.isEmpty else { return true }
        var delivered = true
        for tracker in trackers where !(await tracker.pushList(changes)) { delivered = false }
        return delivered
    }

    @discardableResult
    public func pushRatings(_ changes: [RatingChange]) async -> Bool {
        guard !changes.isEmpty else { return true }
        var delivered = true
        for tracker in trackers where !(await tracker.pushRatings(changes)) { delivered = false }
        return delivered
    }

    // MARK: - Union reads (P4) — merge across trackers, deduped.

    /// Rank for the earliest-watched dedup: treat the epoch sentinel (a mark with no known watch time —
    /// e.g. a SIMKL show-level `completed` with no `last_watched_at`) as "latest", so a real timestamp from
    /// any tracker wins instead of being discarded by 1970.
    fileprivate static func firstWatchRank(_ date: Date) -> Date {
        date.timeIntervalSince1970 > 0 ? date : .distantFuture
    }

    /// Watched movies across every tracker, deduped by id keeping the **earliest known** `watchedAt` (a
    /// movie watched on any tracker is watched; the earliest real stamp is the true first-watch).
    public func pullWatchedMovies(since: Date?) async -> [WatchedMark] {
        var earliest: [MediaIdentifier: WatchedMark] = [:]
        for tracker in trackers {
            for mark in await tracker.pullWatchedMovies(since: since) {
                if let existing = earliest[mark.item.id],
                   Self.firstWatchRank(existing.watchedAt) <= Self.firstWatchRank(mark.watchedAt) { continue }
                earliest[mark.item.id] = mark
            }
        }
        return Array(earliest.values)
    }

    /// Watched episodes across every tracker, deduped by show+season+episode (earliest known watchedAt).
    public func pullWatchedEpisodes(since: Date?) async -> [WatchedMark] {
        var earliest: [String: WatchedMark] = [:]
        for tracker in trackers {
            for mark in await tracker.pullWatchedEpisodes(since: since) {
                let key = "\(mark.item.id.id.rawValue):\(mark.item.season ?? -1):\(mark.item.episode ?? -1)"
                if let existing = earliest[key],
                   Self.firstWatchRank(existing.watchedAt) <= Self.firstWatchRank(mark.watchedAt) { continue }
                earliest[key] = mark
            }
        }
        return Array(earliest.values)
    }

    /// Ratings across every tracker, deduped by id keeping the **latest** `ratedAt` (a rating changed most
    /// recently on any tracker is the freshest opinion). Maps to a local reaction (P5, two-way).
    public func pullRatings(since: Date?) async -> [RatingChange] {
        var latest: [MediaIdentifier: RatingChange] = [:]
        for tracker in trackers {
            for change in await tracker.pullRatings(since: since) {
                if let existing = latest[change.id], existing.ratedAt >= change.ratedAt { continue }
                latest[change.id] = change
            }
        }
        return Array(latest.values)
    }

    /// Whole watched shows (series-level) across every tracker, deduped by id keeping the earliest known
    /// watchedAt (SIMKL show-level `completed` often carries no time → epoch sentinel, which must not win).
    public func pullWatchedShows(since: Date?) async -> [WatchedMark] {
        var earliest: [MediaIdentifier: WatchedMark] = [:]
        for tracker in trackers {
            for mark in await tracker.pullWatchedShows(since: since) {
                if let existing = earliest[mark.item.id],
                   Self.firstWatchRank(existing.watchedAt) <= Self.firstWatchRank(mark.watchedAt) { continue }
                earliest[mark.item.id] = mark
            }
        }
        return Array(earliest.values)
    }

    /// Trackers that ERRORED during the pulls since this was last called (and clears their flags). Subtract
    /// these from the reachable set before advancing watermarks — see `WatchTracker.consumePullFailure`.
    public func trackersWithPullFailures() async -> Set<TrackerID> {
        let failed = await withTaskGroup(of: TrackerID?.self) { group in
            for tracker in trackers {
                group.addTask { await tracker.consumePullFailure() ? tracker.id : nil }
            }
            var failed = Set<TrackerID>()
            for await id in group { if let id { failed.insert(id) } }
            return failed
        }
        // A partial pull logged identically to a complete one: the caller prints who was connected and
        // reachable, and this set — the reason a watermark is held back — was computed and never said (#33).
        if !failed.isEmpty {
            DenLog.shared.error(.library, "tracker pull failed for "
                + "[\(failed.map(\.rawValue).sorted().joined(separator: ", "))] — their watermark is held "
                + "back, so that window is re-read on the next pull")
        }
        return failed
    }

    /// The union of every tracker's watchlist, deduped by id keeping the **earliest known** addedAt (when it
    /// was first watchlisted on any tracker).
    public func pullWatchlist(since: Date?) async -> [WatchlistEntry] {
        await pullWatchlistDetailed(since: since).entries
    }

    /// The union (for adds) **and** each tracker's own list with a completeness verdict (for removals).
    ///
    /// One pass: the union alone can't drive removals, because it loses which tracker said what and whether
    /// that tracker actually enumerated anything. Pulling twice would double every request.
    public func pullWatchlistDetailed(
        since: Date?
    ) async -> (entries: [WatchlistEntry], snapshots: [WatchlistReconciler.Snapshot]) {
        var earliest: [MediaIdentifier: WatchlistEntry] = [:]
        var snapshots: [WatchlistReconciler.Snapshot] = []
        for tracker in trackers {
            let entries = await tracker.pullWatchlist(since: since)
            let complete = await tracker.consumeWatchlistWasComplete()
            snapshots.append(.init(tracker: tracker.id, entries: Set(entries.map(\.id)), isComplete: complete))
            for entry in entries {
                if let existing = earliest[entry.id],
                   Self.firstWatchRank(existing.addedAt) <= Self.firstWatchRank(entry.addedAt) { continue }
                earliest[entry.id] = entry
            }
        }
        return (Array(earliest.values), snapshots)
    }
}

/// Fans a single title's scrobbles out to every tracker (TRACK-01). Sequential across providers (natural
/// pacing); per-provider batching/serialization is inside each tracker's client.
struct FanoutScrobbler: Scrobbling {
    let item: TrackedItem
    let trackers: [any WatchTracker]
    func scrobble(_ action: ScrobbleAction, progress: Double) async {
        // A ready build must not let `stop` create a tracker watch before the library batch carrying that
        // viewing is accepted: the switch may fence that batch, and then v3 would deliver the viewing again.
        // The durable journal sends the completed watch after the batch; pause preserves now-watching without
        // creating history. Stops below the 80% watch bar remain safe and useful.
        let safeAction: ScrobbleAction = action == .stop && progress >= 80 ? .pause : action
        for tracker in trackers { await tracker.scrobble(safeAction, item: item, progress: progress) }
    }
}
