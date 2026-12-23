import Foundation

/// The SIMKL `WatchTracker` (TRACK-01 P2). SIMKL has no real-time scrobble, so this maps the
/// scrobble protocol to SIMKL's model: on a **stop at ≥80%** (watched), add the movie/episode to
/// `/sync/history`; start/pause are no-ops. Reads its token live (connecting after launch works) and
/// no-ops when disconnected. SIMKL tokens never expire → no refresh.
public struct SimklTracker: WatchTracker {
    public let id = TrackerID.simkl
    public var isConnected: Bool { !(token()?.isEmpty ?? true) }
    public var deliveryIdentity: String? { TrackerIdentity.fingerprint(token()) }
    public var libraryAccountID: String? { TrackerIdentity.simkl(token()) }
    /// A stop at/above this percent counts as watched.
    ///
    /// Derived from the library's own bar rather than set beside it. At a fixed 80, a stop between the two marked a title watched on SIMKL while the local record stayed in progress, so
    /// Continue Watching still offered it and the row still drew a partial bar: one stop, two answers (#33).
    /// In percent because that is what the player reports; the library keeps the same bar as a fraction.
    static let watchedProgress = LibraryRecord.watchedThreshold * 100
    private let client: SimklClient
    private let token: @Sendable () -> String?
    /// Set when a pull errors, so the caller can hold the watermark back. A struct, so the flag lives in a
    /// reference box shared by copies — SimklTracker is passed around by value.
    private let pullFailed = SyncFlag()
    /// Set only when a watchlist pull genuinely enumerated both categories. An activities-gated SKIP returns
    /// no entries because nothing changed — not because the list is empty — so it must not count as complete.
    private let watchlistComplete = SyncFlag()
    /// The window SIMKL's last 429 asked for, until the outbox takes it (see `WatchTracker.consumeRetryAfter`).
    private let retryHint = RetryHint()
    private let journalCache: SimklJournalCache

    public func journalSnapshot() async throws -> TrackerJournalSnapshot {
        guard let token = token(), !token.isEmpty else { throw SimklError.unauthorized }
        let items: [SimklItem]
        do {
            items = try await journalCache.refresh(client: client, token: token)
        } catch {
            noteRateLimit(error)   // the delivery preflight reads this; a 429 here delays the retry too
            throw error
        }
        var watched = items.filter { $0.status == "completed" || $0.lastWatchedAt != nil }.map {
            WatchedMark(item: TrackedItem(id: $0.id), watchedAt: $0.lastWatchedAt ?? Date(timeIntervalSince1970: 0))
        }
        for item in items {
            watched += (item.episodes ?? []).map {
                WatchedMark(item: TrackedItem(id: item.id, season: $0.season, episode: $0.episode), watchedAt: $0.at ?? Date(timeIntervalSince1970: 0))
            }
        }
        return TrackerJournalSnapshot(watched: watched,
            watchlist: items.filter { $0.status == "plantowatch" }.map {
                WatchlistEntry(id: $0.id, addedAt: $0.addedToWatchlistAt ?? Date(timeIntervalSince1970: 0))
            },
            ratings: items.compactMap { item in
                guard item.userRating != nil || item.userRatedAt != nil else { return nil }
                return RatingChange(id: item.id, rating: item.userRating, ratedAt: item.userRatedAt ?? Date(timeIntervalSince1970: 0))
            },
            // The feed asks for every episode SIMKL knows about, the synthesized rows for shows completed in
            // bulk included (SimklClient.episodeScope), so an episode absent from `watched` really is
            // unwatched — which is what lets the policy judge an un-watch instead of holding it forever.
            episodesComplete: true)
    }

    /// Where refusals are recorded. Defaults to the process-wide circuit, which is what production wants;
    /// tests pass their own so they neither observe nor clobber another suite's state.
    private let circuit: TrackerCircuit

    /// `cacheDirectories` is where the journal cache's file may live, in preference order; nil is the real
    /// search (Application Support, then Caches). Tests pass their own so a suite neither reads another's
    /// snapshot nor writes into the user's own directories.
    public init(client: SimklClient, token: @escaping @Sendable () -> String?,
                circuit: TrackerCircuit = .shared, cacheDirectories: [URL]? = nil) {
        self.client = client
        self.token = token
        self.circuit = circuit
        self.journalCache = SimklJournalCache(directories: cacheDirectories)
    }

    public func consumePullFailure() async -> Bool { pullFailed.consume() }
    public func consumeWatchlistWasComplete() async -> Bool { watchlistComplete.consume() }
    public func consumeRetryAfter() async -> Date? { retryHint.consume() }

    private func noteRateLimit(_ error: any Error) {
        if case SimklError.rateLimited(let wait) = error { retryHint.note(seconds: wait) }
    }

    /// The circuit opens only on a 401/403 — a credential SIMKL will not take — never on a timeout, a 5xx or a
    /// rate limit, so this reports a bad token rather than a bad minute.
    public func refusesCredential() async -> Bool { await circuit.isOpen(id) }

    public func reachable() async -> Bool {
        guard let token = token(), !token.isEmpty else { return false }
        return (try? await client.activities(token: token)) != nil
    }

    /// Feed the circuit from what SIMKL actually said. Only a refusal of the CREDENTIAL counts — a timeout, a
    /// 5xx or a rate limit is a bad minute, not a bad token, and must keep retrying. A rate limit's window is
    /// kept for the outbox instead, so the retry waits it out.
    ///
    /// Without this, a refused token was indistinguishable from an outage: `deliver` answered `false` the same
    /// way for 401, 429 and 500, so every queued write stayed owed to SIMKL and was retried on every drain,
    /// forever. SIMKL is the only provider whose acceptance can retire anything at all, so the queue could
    /// never drain again until the token was fixed.
    private func noteRefusal(_ error: any Error) async {
        if case SimklError.rateLimited(let wait) = error { retryHint.note(seconds: wait); return }
        if case SimklError.unauthorized = error {
            await circuit.refused(id, status: 401)
            return
        }
        guard case SimklError.http(let status) = error else { return }
        await circuit.refused(id, status: status)
    }

    public func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {
        // SIMKL records completed views only: mark watched once, on a stop past the threshold.
        guard action == .stop, progress >= Self.watchedProgress else { return }
        guard let token = token(), !token.isEmpty, let body = Self.historyBody(for: item) else { return }
        do {
            try await client.addToHistory(body: body, token: token)
            await circuit.succeeded(id)
        } catch {
            // Best-effort for playback — this never throws at the player — but no longer silent. It is the one
            // write that happens at the moment of viewing and it has no outbox behind it, so a swallowed
            // failure was a watch that simply never reached SIMKL, with nothing anywhere to say so.
            await noteRefusal(error)
            DenLog.shared.error(.library,
                "SIMKL scrobble failed for \(item.id.mediaType.rawValue):\(item.id.id.rawValue): \(DenLog.errorClass(error))")
        }
        await journalCache.invalidate()
    }

    public func pushWatched(_ marks: [WatchedMark]) async -> Bool {
        await deliver { try await client.addWatched(marks, token: $0) }
    }

    public func pushUnwatched(_ items: [TrackedItem]) async -> Bool {
        let marks = items.map { WatchedMark(item: $0, watchedAt: Date(timeIntervalSince1970: 0)) }
        return await deliver { try await client.removeWatched(marks, token: $0) }   // /sync/history/remove
    }

    public func pushList(_ changes: [ListChange]) async -> Bool {
        let adds = changes.filter(\.added).map(\.id)
        // Remove uses bare ids on /sync/history/remove (asymmetric with add-to-list); bare ids let a whole
        // show leave the list, which the episode-shaped history body couldn't express.
        let removes = changes.filter { !$0.added }.map(\.id)
        let addOK = adds.isEmpty ? true : await deliver { try await client.addToList(adds, status: "plantowatch", token: $0) }
        let removeOK = removes.isEmpty ? true : await deliver { try await client.removeFromList(removes, token: $0) }
        return addOK && removeOK
    }

    public func pushRatings(_ changes: [RatingChange]) async -> Bool {
        await deliver { try await client.syncRatings(changes, token: $0) }
    }

    /// Whether a write was **delivered** — `true` if not connected (nothing to send) or it succeeded,
    /// `false` only on a real failure so the outbox retries. SIMKL tokens never expire → no refresh.
    private func deliver(_ op: (String) async throws -> Void) async -> Bool {
        guard let token = token(), !token.isEmpty else { return true }   // disconnected → nothing to deliver
        // Held back while the circuit is open: a write to a tracker that is refusing the credential can only fail,
        // and the outbox retains it either way, so it loses nothing by waiting for the circuit to close.
        guard await !circuit.isOpen(id) else { return false }
        do {
            try await op(token)
            await circuit.succeeded(id)
            await journalCache.invalidate()
            return true
        } catch SimklError.unresolved(let buckets) {
            // SIMKL reached, wrote what it could, and said it does not know some of the ids. That is a
            // permanent answer about those ids, not a transient failure, so a retry can only be told the same
            // thing — and treating it as undelivered kept every command grouped with them queued forever.
            // Count it delivered so the queue drains, and say plainly what did not land.
            await circuit.succeeded(id)
            await journalCache.invalidate()
            DenLog.shared.error(.library,
                "SIMKL could not resolve \(buckets.joined(separator: ", ")) — the rest of the batch landed")
            return true
        } catch {
            await noteRefusal(error)
            DenLog.shared.error(.library, "SIMKL write failed: \(DenLog.errorClass(error))")
            await journalCache.invalidate()
            return false
        }
    }

    public func pullWatchedMovies(since: Date?) async -> [WatchedMark] {
        await pull(since: since, type: .movie, changed: \.moviesCompleted, fetch: client.allMovies) { $0.status == "completed" }
            .map { WatchedMark(item: TrackedItem(id: $0.id), watchedAt: $0.lastWatchedAt ?? Date(timeIntervalSince1970: 0)) }
    }

    /// Shows SIMKL marks **completed** (series-level watched), gated on the `showsCompleted` activity stamp.
    public func pullWatchedShows(since: Date?) async -> [WatchedMark] {
        await pull(since: since, type: .tv, changed: \.showsCompleted, fetch: client.allShows) { $0.status == "completed" }
            .map { WatchedMark(item: TrackedItem(id: $0.id), watchedAt: $0.lastWatchedAt ?? Date(timeIntervalSince1970: 0)) }
    }

    /// The watchlist spans movies **and** shows — pull both `all-items/{movies,shows}` (each activity-gated)
    /// and union the plantowatch ids, else a plantowatch show never syncs down.
    public func pullWatchlist(since: Date?) async -> [WatchlistEntry] {
        async let movies = pullDetailed(since: since, type: .movie, changed: \.watchlist, fetch: client.allMovies) { $0.status == "plantowatch" }
        async let shows = pullDetailed(since: since, type: .tv, changed: \.showsWatchlist, fetch: client.allShows) { $0.status == "plantowatch" }
        let (movieItems, moviesEnumerated) = await movies
        let (showItems, showsEnumerated) = await shows
        // Complete only if BOTH halves were enumerated — a partial union can't testify about what's absent.
        if moviesEnumerated && showsEnumerated { watchlistComplete.set() }
        // SIMKL all-items exposes no per-item watchlist-add time → epoch sentinel (the reconciler stamps now()).
        return (movieItems + showItems).map { WatchlistEntry(id: $0.id, addedAt: $0.addedToWatchlistAt ?? Date(timeIntervalSince1970: 0)) }
    }

    /// Ratings across movies + shows, activities-gated on the per-type `rated_at` stamp (mandatory — a
    /// naive full pull risks a client_id suspension). Reads `user_rating` from the all-items payload.
    ///
    /// SIMKL's all-items carries **no per-item rating time**, only the category-wide `rated_at`. Stamping
    /// every pulled rating with that near-`now()` value made SIMKL always win the cross-tracker LWW union
    /// and let a stale SIMKL rating clobber a fresher local reaction. So we stamp pulled ratings at epoch:
    /// they **apply only when there's no local reaction and never override one** (the reconcile guard treats
    /// any real local stamp as newer), and a tracker with real per-item timestamps wins the union. The stamp is
    /// still used to *gate* the fetch (skip when unchanged). (A SIMKL rating *changed* over an existing
    /// reaction won't propagate — acceptable; the alternative was clobbering fresh data.)
    public func pullRatings(since: Date?) async -> [RatingChange] {
        guard let token = token(), !token.isEmpty else { return [] }
        let activities: SimklActivities
        do { activities = try await client.activities(token: token) } catch { pullFailed.set(); return [] }
        if activities.all != nil {
            do { return try await journalSnapshot().ratings } catch { pullFailed.set(); return [] }
        }
        func rated(_ stamp: Date?, _ fetch: @Sendable (Date?, String) async throws -> [SimklItem]) async -> [RatingChange] {
            guard let stamp else { return [] }                       // never rated → nothing to pull
            if let since, stamp <= since { return [] }               // unchanged since last pull → skip
            let items: [SimklItem]
            do { items = try await fetch(since, token) } catch { pullFailed.set(); return [] }
            return items.compactMap { item in
                item.userRating.map { RatingChange(id: item.id, rating: $0, ratedAt: item.userRatedAt ?? Date(timeIntervalSince1970: 0)) }
            }
        }
        async let movies = rated(activities.moviesRated, client.allMovies)
        async let shows = rated(activities.showsRated, client.allShows)
        return await movies + shows
    }

    /// Activities-gated fetch (mandatory — a naive full pull risks a client_id suspension): read the
    /// last-modified stamp; skip the fetch when the category hasn't changed since `since`, else pull
    /// `date_from`-filtered items via `fetch` and keep those matching `include`.
    private func pull(since: Date?, type: MediaType, changed: @Sendable (SimklActivities) -> Date?,
                      fetch: @Sendable (Date?, String) async throws -> [SimklItem],
                      include: (SimklItem) -> Bool) async -> [SimklItem] {
        await pullDetailed(since: since, type: type, changed: changed, fetch: fetch, include: include).items
    }

    /// As `pull`, but also reports whether the category was genuinely ENUMERATED. A gated skip and a failure
    /// both yield no items for reasons unrelated to the list's contents, and the removal reconciler must be
    /// able to tell those apart from "the list is empty".
    private func pullDetailed(since: Date?, type: MediaType, changed: @Sendable (SimklActivities) -> Date?,
                              fetch: @Sendable (Date?, String) async throws -> [SimklItem],
                              include: (SimklItem) -> Bool) async -> (items: [SimklItem], enumerated: Bool) {
        guard let token = token(), !token.isEmpty else { return ([], false) }
        let activities: SimklActivities
        do {
            activities = try await client.activities(token: token)
        } catch {
            // Not "nothing changed" — we don't KNOW. Flag it so the watermark holds; otherwise the next pull
            // gates on a newer `since` and skips this window's change permanently.
            pullFailed.set()
            return ([], false)
        }
        if activities.all != nil {
            do {
                let items = try await journalCache.refresh(client: client, token: token)
                // The complete cache is shared by reads and delivery preflight. Type filtering matters:
                // each legacy method still requests one category, not a second copy of the union.
                let selected = items.filter { $0.id.mediaType == type }
                return (selected.filter(include), true)
            } catch { pullFailed.set(); return ([], false) }
        }
        // Category never active → genuinely nothing there, which IS a complete answer.
        guard let modified = changed(activities) else { return ([], true) }
        // Unchanged since the last pull → we skipped the fetch, so we know nothing about its contents.
        if let since, modified <= since { return ([], false) }
        do {
            return (try await fetch(since, token).filter(include), true)
        } catch {
            pullFailed.set()
            return ([], false)
        }
    }

    /// The `/sync/history` payload: a movie by tmdb id, or an episode nested under its show + season.
    /// A show with no season/episode can't be marked (nothing to add) → nil.
    static func historyBody(for item: TrackedItem) -> Data? {
        let tmdb = item.id.id.rawValue
        let json: String
        switch item.id.mediaType {
        case .movie:
            json = #"{"movies":[{"ids":{"tmdb":\#(tmdb)}}]}"#
        case .tv:
            guard let season = item.season, let episode = item.episode else { return nil }
            json = #"{"shows":[{"ids":{"tmdb":\#(tmdb)},"seasons":[{"number":\#(season),"episodes":[{"number":\#(episode)}]}]}]}"#
        case .person:
            return nil
        }
        return Data(json.utf8)
    }
}
