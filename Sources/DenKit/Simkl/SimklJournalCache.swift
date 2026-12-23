import CryptoKit
import Foundation

/// One serialized, persisted account-scoped cache. A failure never advances its activity watermark.
actor SimklJournalCache {
    private struct State: Codable {
        var all: String
        var removed: String?
        var items: [SimklItem]
        /// The episode scope these items were fetched under. Absent in a cache written before the scope
        /// mattered, which counts as a mismatch.
        var scope: String?
    }
    private var state: State?
    private var account: String?
    private var table: KeyValueTable?
    private var refreshing: Task<[SimklItem], any Error>?
    private var invalidation: UInt64 = 0
    private var refreshedInvalidation: UInt64 = 0
    /// Where the cache file may live, in preference order; nil means the real search. A LIST rather than one
    /// path because the fallback is the behaviour worth testing: the first candidate failing is the whole
    /// point of having a second, and on a real Apple TV it always does.
    private let directories: [URL]?

    init(directories: [URL]? = nil) { self.directories = directories }

    func invalidate() { invalidation &+= 1 }

    /// Application Support first, Caches as the fallback a real Apple TV needs — it refuses the former.
    private static func defaultDirectories() -> [URL] {
        [FileManager.SearchPathDirectory.applicationSupportDirectory, .cachesDirectory].compactMap {
            try? FileManager.default.url(for: $0, in: .userDomainMask, appropriateFor: nil, create: true)
        }
    }

    /// Point the cache at one account's own table, reading back whatever it already holds.
    private func adopt(account identity: String) throws {
        table = nil
        for url in directories ?? Self.defaultDirectories() {
            if let opened = try? KeyValueTable(
                path: url.appendingPathComponent("den-simkl-cache-\(identity).sqlite").path, table: "snapshot") {
                table = opened
                break
            }
        }
        guard let table else { throw LibraryStoreError() }
        state = try table.readAll()["state"].flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        account = identity
    }

    /// The stamp a cached snapshot is keyed on: SIMKL's account-wide `all` when it sends one, else the newest
    /// stamp across every category the journal covers — anime and the removal stamp included.
    ///
    /// Without a fallback this threw, so on an account whose activities carry no `all` the delivery preflight
    /// failed on every single drain and no push was ever acknowledged. It has to span everything, though: this
    /// cursor is the only thing deciding whether the cached snapshot is served unchanged (`prior.all == all`
    /// below), so a category left out of it is a change the preflight never sees. A removal-only change would
    /// keep serving a snapshot that still holds the removed title — and triage would then acknowledge a push
    /// that never landed.
    private static func watermark(_ activities: SimklActivities) -> String? {
        if let all = activities.all { return all }
        let stamps = [activities.moviesCompleted, activities.showsCompleted, activities.watchlist,
                      activities.showsWatchlist, activities.moviesRated, activities.showsRated,
                      activities.anime, activities.removed.flatMap(TrackerDate.parse)]
        guard let newest = stamps.compactMap({ $0 }).max() else { return nil }
        return TrackerDate.string(from: newest)
    }

    func refresh(client: SimklClient, token: String) async throws -> [SimklItem] {
        let identity = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        if account == identity, let refreshing { return try await refreshing.value }
        if account != identity { try adopt(account: identity) }
        guard let table else { throw LibraryStoreError() }
        // A cache built under a narrower episode scope cannot be topped up by a delta: every show with no
        // recent activity would keep its incomplete episode array, and the snapshot would then claim a
        // coverage it does not have. Discard it and enumerate the whole set again.
        let prior = state.flatMap { $0.scope == SimklClient.episodeScope ? $0 : nil }
        let capturedInvalidation = invalidation
        let force = capturedInvalidation != refreshedInvalidation
        let task = Task { () throws -> [SimklItem] in
            let activities = try await client.activities(token: token)
            guard let all = Self.watermark(activities) else { throw SimklError.decoding("Missing activity watermark") }
            if prior?.all == all && !force { return prior?.items ?? [] }
            var items: [SimklItem]
            if let prior {
                let since = force ? TrackerDate.parse(prior.all).map { TrackerDate.string(from: $0.addingTimeInterval(-1)) } ?? prior.all : prior.all
                let delta = try await client.journalItems(since: since, token: token)
                var merged = Dictionary(prior.items.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
                for item in delta { merged[item.id] = item }
                if activities.removed != prior.removed {
                    let ids = Set(try await client.journalItems(since: nil, idsOnly: true, token: token).map(\.id))
                    merged = merged.filter { ids.contains($0.key) }
                }
                items = Array(merged.values)
            } else {
                // The untyped all-items endpoint returns movies, shows and anime together. Using it here makes
                // a cold snapshot one request, matching the aggregate delta path below, instead of three serial
                // category requests that carry the same account-wide snapshot semantics.
                items = try await client.journalItems(since: nil, token: token)
            }
            let updated = State(all: all, removed: activities.removed, items: items,
                                scope: SimklClient.episodeScope)
            try table.apply(put: [(key: "state", value: try JSONEncoder().encode(updated))])
            if self.account == identity {
                self.state = updated
                self.refreshedInvalidation = capturedInvalidation
            }
            return items
        }
        refreshing = task
        defer { if account == identity { refreshing = nil } }
        return try await task.value
    }
}
