import DenKit
import DenLibraryClient
import Foundation
import SQLite3
import Testing
@testable import Den

/// A series must never read "watched" with no episode marked — the library flag alone is not
/// authoritative for a series (AUD-02). Every "mark watched" entry point outside Detail (the Watchlist
/// card menu, poster context menus) shares `SeriesWatchedCascade` with the Detail page's Seen button.
@MainActor
@Suite("Series watched cascade")
struct SeriesWatchedCascadeTests {
    private enum SQLiteTestError: Error { case open(String), execute(String) }
    private struct Home {
        let directory: URL
        let library: String
        let episodes: String
    }

    private func season(_ n: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(n), seasonNumber: n, name: "", overview: "", posterPath: nil,
              episodeCount: episodes, airDate: nil)
    }

    private func seriesDetail(_ id: MediaIdentifier) -> MediaDetail {
        MediaDetail(identifier: id, title: "Show", overview: "", tagline: nil, posterPath: "/p.jpg",
                   backdropPath: nil, voteAverage: 8, releaseDate: nil, genres: [], runtime: nil,
                   status: nil, homepage: nil, seasons: [season(1, 3), season(2, 2)])
    }

    private func home() throws -> Home {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-watchlist-cascade-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return Home(directory: directory, library: directory.appendingPathComponent("library.sqlite").path,
                    episodes: directory.appendingPathComponent("episodes.sqlite").path)
    }

    private func executeSQLite(_ sql: String, at path: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(path, &database) == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(database)
            throw SQLiteTestError.open(message)
        }
        defer { sqlite3_close(database) }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
            defer { sqlite3_free(error) }
            throw SQLiteTestError.execute(error.map { String(cString: $0) } ?? "exec failed")
        }
    }

    @Test("marking a series watched via the shared path marks every aired episode, not just the title row")
    func test_markWatched_cascadesEveryEpisode() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(101, .tv)
        let detail = seriesDetail(id)
        episodes.resolveShape = { _ in detail }

        await SeriesWatchedCascade.markWatched(id, library: library, episodes: episodes)

        for season in 1...2 {
            let count = season == 1 ? 3 : 2
            for episode in 1...count {
                #expect(episodes.isWatched(series: id, season: season, episode: episode),
                        "S\(season)E\(episode) should be marked watched")
            }
        }
        #expect(library.isWatched(id), "the title row still carries the watched flag too")
    }

    @Test("a film still just flips the library flag — no episode store involved")
    func test_markWatched_filmUnchanged() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(603, .movie)
        episodes.resolveShape = { _ in Issue.record("a film must never resolve a season layout"); return nil }

        await SeriesWatchedCascade.markWatched(id, library: library, episodes: episodes)

        #expect(library.isWatched(id))
    }

    @Test("no season layout fails the action: no flag, no episode marks, no delivery")
    func test_markWatched_noLayoutFailsWithoutWriting() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(202, .tv)
        var deliveries = 0
        episodes.onChange = { deliveries += 1 }

        // resolveShape left nil.
        #expect(!(await SeriesWatchedCascade.markWatched(id, library: library, episodes: episodes)))
        // Offline / TMDB lookup failure: resolveShape answers nil.
        episodes.resolveShape = { _ in nil }
        #expect(!(await SeriesWatchedCascade.markWatched(id, library: library, episodes: episodes)))

        #expect(!library.isWatched(id), "a failed layout load must not leave a bare watched flag")
        #expect(!episodes.isWatched(series: id, season: 1, episode: 1))
        #expect(deliveries == 0)
    }

    @Test("the same intent succeeds once the layout is available again (Retry)")
    func test_markWatched_retrySucceedsAfterLayoutRecovers() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(203, .tv)
        let detail = seriesDetail(id)
        episodes.resolveShape = { _ in nil }

        #expect(!(await SeriesWatchedCascade.markWatched(id, library: library, episodes: episodes)))
        episodes.resolveShape = { _ in detail }
        #expect(await SeriesWatchedCascade.markWatched(id, library: library, episodes: episodes))

        #expect(library.isWatched(id))
        #expect(episodes.isWatched(series: id, season: 2, episode: 2))
    }

    @Test("set(...) marks a single season without touching the library's whole-series flag")
    func test_set_singleSeasonLeavesLibraryFlagAlone() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(303, .tv)
        let detail = seriesDetail(id)

        await SeriesWatchedCascade.set(detail, watched: true, season: 1, library: library, episodes: episodes)

        #expect(episodes.isWatched(series: id, season: 1, episode: 1))
        #expect(episodes.isWatched(series: id, season: 1, episode: 3))
        #expect(!episodes.isWatched(series: id, season: 2, episode: 1), "season 2 wasn't marked")
        #expect(!library.isWatched(id), "a part-watched show must not read as finished")
    }

    /// The iPhone's rule (PairedLibrarySessionTests, "season marks follow completeness"): the last unwatched season
    /// completes the series, an unwatch of any season clears the series flag and only that season's episodes.
    @Test("marking the last unwatched season watched marks the series watched; unwatching a season clears it")
    func test_set_seasonsFollowCompleteness() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let id = MediaIdentifier(304, .tv)
        let detail = seriesDetail(id)

        await SeriesWatchedCascade.set(detail, watched: true, season: 1, library: library, episodes: episodes)
        #expect(!library.isWatched(id))
        await SeriesWatchedCascade.set(detail, watched: true, season: 2, library: library, episodes: episodes)
        #expect(library.isWatched(id), "every aired episode is watched, so the series is")

        await SeriesWatchedCascade.set(detail, watched: false, season: 2, library: library, episodes: episodes)
        #expect(!library.isWatched(id), "unwatching a season clears the series flag")
        #expect(!episodes.isWatched(series: id, season: 2, episode: 1))
        #expect(episodes.isWatched(series: id, season: 1, episode: 3), "the other season stays watched")

        await SeriesWatchedCascade.set(detail, watched: true, library: library, episodes: episodes)
        #expect(library.isWatched(id))
        await SeriesWatchedCascade.set(detail, watched: false, library: library, episodes: episodes)
        #expect(!library.isWatched(id))
        #expect(!episodes.isWatched(series: id, season: 1, episode: 1), "an unwatch of the series resets it")
    }

    @Test("an episode-store reset refusal cannot commit the title or publish success")
    func episodeStoreRefusalKeepsBothDurableLayersWatched() async throws {
        let fixture = try home()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let detail = seriesDetail(MediaIdentifier(404, .tv))
        let titleStore = try SQLiteLibraryStore(path: fixture.library)
        let library = LibraryModel(store: titleStore)
        #expect(await library.setWatched(detail.asItem, watched: true))
        let episodes = EpisodeProgressStore(
            path: fixture.episodes, defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        )
        #expect(episodes.markEpisode(series: detail.identifier, season: 1, episode: 1,
                                     watched: true, seriesItem: detail.asItem))
        var deliveries = 0
        episodes.onChange = { deliveries += 1 }
        try executeSQLite(
            "CREATE TRIGGER reject_episode_reset BEFORE INSERT ON \(EpisodeLibraryModel.tableName) "
                + "BEGIN SELECT RAISE(ABORT, 'episode reset refused'); END;",
            at: fixture.episodes
        )

        #expect(!(await SeriesWatchedCascade.markUnwatched(
            detail.asItem, library: library, episodes: episodes
        )))
        #expect(library.isWatched(detail.identifier), "the title must not commit after the episode refusal")
        #expect(episodes.isWatched(series: detail.identifier, season: 1, episode: 1))
        #expect(deliveries == 0, "a refused two-store action must not wake tracker/sync delivery")

        let reopened = EpisodeProgressStore(
            path: fixture.episodes, defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        )
        #expect(reopened.isWatched(series: detail.identifier, season: 1, episode: 1),
                "the refused reset must still be watched after durable reopen")
        #expect(await (try SQLiteLibraryStore(path: fixture.library)).item(detail.identifier)?.status.value == .watched)
    }

    @Test("a title-store refusal restores exact episode rows before reporting failure")
    func titleStoreRefusalRollsBackEpisodesDurably() async throws {
        let fixture = try home()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let detail = seriesDetail(MediaIdentifier(405, .tv))
        let titleStore = try SQLiteLibraryStore(path: fixture.library)
        let library = LibraryModel(store: titleStore)
        #expect(await library.setWatched(detail.asItem, watched: true))
        let defaults = try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        let episodes = EpisodeProgressStore(path: fixture.episodes, defaults: defaults)
        #expect(episodes.markEpisode(series: detail.identifier, season: 1, episode: 1,
                                     watched: true, seriesItem: detail.asItem))
        var deliveries = 0
        episodes.onChange = { deliveries += 1 }
        try executeSQLite(
            "CREATE TRIGGER reject_title_reset BEFORE INSERT ON records "
                + "BEGIN SELECT RAISE(ABORT, 'title reset refused'); END;",
            at: fixture.library
        )

        #expect(!(await SeriesWatchedCascade.markUnwatched(
            detail.asItem, library: library, episodes: episodes
        )))
        #expect(library.isWatched(detail.identifier))
        #expect(episodes.isWatched(series: detail.identifier, season: 1, episode: 1),
                "the current projection is restored before the refusal reaches the UI")
        #expect(deliveries == 0, "delivery remains withheld until the title store accepts")

        let reopenedEpisodes = EpisodeProgressStore(path: fixture.episodes, defaults: defaults)
        #expect(reopenedEpisodes.isWatched(series: detail.identifier, season: 1, episode: 1))
        #expect(await (try SQLiteLibraryStore(path: fixture.library)).item(detail.identifier)?.status.value == .watched)
    }

    @Test("rollback only restores rows still owned by the refused attempt")
    func rollbackPreservesNewerEpisodeAuthority() throws {
        let fixture = try home()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let detail = seriesDetail(MediaIdentifier(406, .tv))
        let defaults = try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        let table = try KeyValueTable(path: fixture.episodes, table: EpisodeLibraryModel.tableName)
        try table.apply(put: [(key: "unrelated-household-row", value: Data("kept".utf8))])
        let episodes = EpisodeProgressStore(path: fixture.episodes, defaults: defaults,
                                            now: { Date(timeIntervalSince1970: 200) })
        #expect(episodes.record(series: detail.identifier, season: 1, episode: 1, fraction: 1,
                                seriesItem: detail.asItem, at: Date(timeIntervalSince1970: 100)))
        let snapshot = try #require(episodes.mutationSnapshot(series: detail.identifier))
        #expect(episodes.clear(series: detail.identifier, notify: false))
        let receipt = episodes.mutationReceipt(since: snapshot)
        #expect(episodes.record(series: detail.identifier, season: 1, episode: 1, fraction: 0.4,
                                seriesItem: detail.asItem, at: Date(timeIntervalSince1970: 300)))

        #expect(episodes.restore(receipt))
        #expect(episodes.fraction(series: detail.identifier, season: 1, episode: 1) == 0.4,
                "a newer write no longer equal to the attempt's after-image owns the row")
        #expect(try table.read("unrelated-household-row") == Data("kept".utf8),
                "bounded point reads/writes leave unrelated household rows untouched")

        let reopened = EpisodeProgressStore(path: fixture.episodes, defaults: defaults)
        #expect(reopened.fraction(series: detail.identifier, season: 1, episode: 1) == 0.4)
    }
}
