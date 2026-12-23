import DenKit
import Foundation
import Testing
@testable import Den

/// AUD-02 — watch state has one source of truth (library flag), synced from episode completion.
@MainActor
@Suite("Watch state unify")
struct WatchStateUnifyTests {
    @Test("a higher viewing reset beats an older viewing even with a lower wall timestamp")
    func skewedEpisodeReset() throws {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(101, .tv)
        let seen = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 101), season: 1, episode: 1,
                              progress: WireProgress(value: 1, at: WireStamp(t: 2000, c: 0, d: "a"), viewing: 1))
        _ = store.mergeFromLog(episodes: [try #require(EpisodeState(row: seen))], extras: [:])
        var undo = seen
        undo.progress = WireProgress(value: 0, at: WireStamp(t: 1000, c: 0, d: "b"), viewing: 2)
        _ = store.mergeFromLog(episodes: [try #require(EpisodeState(row: undo))], extras: [:])
        #expect(!store.isWatched(series: id, season: 1, episode: 1))
        let outgoing = try #require(try store.logStates().first.flatMap { try EpisodeRow(state: $0, device: "local", known: undo) })
        #expect(outgoing.progress == undo.progress)
    }

    @Test("bulk episode intent survives restart")
    func bulkEpisodeJournal() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("bulk-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let id = MediaIdentifier(101, .tv)
        let store = EpisodeProgressStore(path: path, defaults: defaults)
        #expect(store.markEpisodes(series: id, coords: (1...510).map { (season: 1, episode: $0) }, watched: true))
        #expect(store.trackerJournal.count == 510)
        let restarted = EpisodeProgressStore(path: path, defaults: defaults)
        #expect(restarted.trackerJournal.count == 510)
        #expect(restarted.canonicalEpisodes.count == 510)
        #expect(restarted.isWatched(series: id, season: 1, episode: 1))
        #expect(restarted.isWatched(series: id, season: 1, episode: 510))
    }

    @Test("repeated Seen/Unseen keeps viewing counters across restart and peer edits")
    func repeatedEpisodeUndo() throws {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("undo-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let id = MediaIdentifier(101, .tv)
        let store = EpisodeProgressStore(path: path, defaults: defaults)
        for _ in 0..<2 {
            #expect(store.markEpisode(series: id, season: 1, episode: 1, watched: true))
            #expect(store.markEpisode(series: id, season: 1, episode: 1, watched: false))
        }
        let latest = try #require(store.canonicalEpisodes["tv:101:1:1"])
        #expect(latest.progress.viewing == 2)
        #expect(latest.progress.value == 0)
        let restarted = EpisodeProgressStore(path: path, defaults: defaults)
        #expect(restarted.canonicalEpisodes["tv:101:1:1"] == latest)
        var peer = latest
        peer.progress = WireProgress(value: 1, at: WireStamp(t: latest.progress.at.t + 100, c: 7, d: "peer"), viewing: 9)
        _ = restarted.mergeFromLog(episodes: [try #require(EpisodeState(row: peer))], extras: [:])
        #expect(restarted.markEpisode(series: id, season: 1, episode: 1, watched: false))
        #expect(restarted.canonicalEpisodes["tv:101:1:1"]?.progress.viewing == 10)
        #expect(restarted.canonicalEpisodes["tv:101:1:1"]?.progress.value == 0)
    }

    private func series(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .tv), title: "S\(id)", overview: "",
                  posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    @Test("episode-complete series counts as watched: hidden + in Watched (AC1)")
    func test_watchState_episodeCompleteCountsAsWatched() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let show = series(101)
        await model.syncSeriesWatched(show, isComplete: true)
        #expect(model.isWatched(show.identifier))
        #expect(model.hidingWatched([show], when: true).isEmpty)          // Hide-Watched drops it
        await model.refresh()
        #expect(model.watched.contains { $0.id == show.identifier })      // appears in Watched
    }

    @Test("Seen button label matches action — marked → un-mark (AC2)")
    func test_watchState_seenButtonTogglesCorrectly() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let show = series(101)
        await model.syncSeriesWatched(show, isComplete: true)
        #expect(model.isWatched(show.identifier))     // label shows "Seen"
        await model.toggleWatched(show)               // pressing "Seen" un-sees
        #expect(!model.isWatched(show.identifier))
    }

    @Test("sync only marks a complete series")
    func test_watchState_syncOnlyWhenComplete() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let show = series(101)
        await model.syncSeriesWatched(show, isComplete: false)
        #expect(!model.isWatched(show.identifier))
    }

    @Test("Detail's rollup leaves a finished series on the watchlist it was added to after its last episode")
    func test_watchState_laterWatchlistAddStands() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let show = series(84773)
        let finished = Date().addingTimeInterval(-86_400 * 400)
        await model.syncSeriesWatched(show, isComplete: true)   // finished long ago, marked watched then
        await model.toggleWatchlist(show)                         // back on the watchlist for its next season
        #expect(model.isInWatchlist(show.identifier))
        for _ in 0..<2 {                                          // Detail opened, and opened again
            await model.syncSeriesWatched(show, isComplete: true, completedAt: finished)
            #expect(model.isInWatchlist(show.identifier))
            #expect(!model.isWatched(show.identifier))
        }
    }

    @Test("Detail's rollup leaves a finished series removed after its last episode removed")
    func test_watchState_laterRemovalStands() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let show = series(84773)
        await model.addToWatchlist(show)
        await model.remove(show.identifier)
        await model.syncSeriesWatched(show, isComplete: true, completedAt: Date().addingTimeInterval(-3_600))
        #expect(!model.isWatched(show.identifier), "not brought back as watched")
        #expect(!model.isInWatchlist(show.identifier))
    }

    @Test("Detail's rollup marks a series watched whose last episode came after it was watchlisted")
    func test_watchState_completionAfterWatchlistAdd() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let show = series(101)
        await model.addToWatchlist(show, at: Date().addingTimeInterval(-86_400))
        await model.syncSeriesWatched(show, isComplete: true, completedAt: Date())
        #expect(model.isWatched(show.identifier))
        // Completed with no mark time (a tracker import): a series the viewer never set anything on.
        let imported = series(102)
        await model.syncSeriesWatched(imported, isComplete: true, completedAt: Date(timeIntervalSince1970: 0))
        #expect(model.isWatched(imported.identifier))
    }

    /// Merging the store's own projected state back in must be a no-op.
    ///
    /// The invariant behind `wireStable`: a mark and the canonical row it was written from mean the same
    /// instant, so re-merging what this device just wrote reports no change and schedules no sync. Honest
    /// caveat — this asserts the property, it does not reproduce the failure that motivated it: the observed
    /// always-changed merge came from a running player, and this test passed both before and after that fix.
    @Test("a progress tick that changes nothing merges to nothing")
    func test_episodeProgress_tickConverges() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(101, .tv)
        store.record(series: id, season: 1, episode: 1, fraction: 0.5, seriesItem: series(101), timeSeconds: 300)
        #expect(!store.mergeFromLog(episodes: store.logStates(), extras: [:]))
        // And again, the way playback does it: re-recording the same position stays converged.
        store.record(series: id, season: 1, episode: 1, fraction: 0.5, seriesItem: series(101), timeSeconds: 300)
        #expect(!store.mergeFromLog(episodes: store.logStates(), extras: [:]))
    }

    @Test("clear(series:) forgets episode progress so the rollup no longer counts it")
    func test_episodeProgress_clear() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(101, .tv)
        store.record(series: id, season: 1, episode: 1, fraction: 0.99,
                     seriesItem: series(101))
        store.clear(series: id)
        #expect(store.fraction(series: id, season: 1, episode: 1) == 0)
        #expect(store.continueWatching().isEmpty)
    }
}

/// AUD-02 AC3 — the seasons header reflects the unified watch state (library flag OR completion).
@MainActor
@Suite("Seasons header label")
struct SeasonsHeaderLabelTests {
    private func state(watched: Int, total: Int) -> SeriesWatchState {
        SeriesWatchState(watchedCount: watched, totalCount: total, nextUp: nil)
    }

    @Test("library-watched (Mark Seen) → All watched even with no episode watched")
    func test_markSeenShowsAllWatched() {
        #expect(SeasonsSection.watchedLabel(state(watched: 0, total: 5), libraryWatched: true) == "All watched")
    }

    @Test("episode-complete → All watched; partway → count; none → nil")
    func test_otherStates() {
        #expect(SeasonsSection.watchedLabel(state(watched: 5, total: 5), libraryWatched: false) == "All watched")
        #expect(SeasonsSection.watchedLabel(state(watched: 2, total: 5), libraryWatched: false) == "2 of 5 watched")
        #expect(SeasonsSection.watchedLabel(state(watched: 0, total: 5), libraryWatched: false) == nil)
    }
}
