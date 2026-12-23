import DenKit
import Foundation
import Testing
@testable import Den

/// Continue-watching progress: per-episode store + the library's in-progress fraction.
@MainActor
@Suite("Watch progress")
struct WatchProgressTests {
    private func source(_ id: String, group: String?, resolution: Resolution) -> RankedStream {
        var metadata = StreamMetadata()
        metadata.resolution = resolution
        let hints = BehaviorHints(bingeGroup: group, notWebReady: false, proxyHeaders: nil,
                                  countryAllowlist: nil, videoHash: nil, videoSize: nil)
        return RankedStream(stream: AddonStream(id: id, url: URL(string: "https://x/\(id)")!,
                                                title: id, behaviorHints: hints),
                            metadata: metadata)
    }

    @Test("a selected series release family is preferred for later episodes and survives relaunch")
    func test_seriesSourceAffinity() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("affinity-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let series = MediaIdentifier(101, .tv)
        EpisodeProgressStore(path: path, defaults: defaults).rememberSourceAffinity(
            series: series, bingeGroup: "PACK-B", resolution: .hd720)

        let restarted = EpisodeProgressStore(path: path, defaults: defaults)
        let candidates = [source("ranked-first", group: "PACK-A", resolution: .fullHD1080),
                          source("same-pack", group: "PACK-B", resolution: .hd720)]
        #expect(restarted.prioritizingSourceAffinity(candidates, series: series,
                                                     episodeStreamID: nil).first?.id == "same-pack")
    }

    @Test("an episode-specific resume source wins over series affinity")
    func test_episodeSourceWinsOverSeriesAffinity() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(101, .tv)
        store.rememberSourceAffinity(series: series, bingeGroup: "PACK-B", resolution: .hd720)
        let candidates = [source("resume", group: "PACK-A", resolution: .fullHD1080),
                          source("same-pack", group: "PACK-B", resolution: .hd720)]
        let resumeID = DeadStreamStore.identity(candidates[0])
        #expect(store.prioritizingSourceAffinity(candidates, series: series,
                                                 episodeStreamID: resumeID).first?.id == "resume")
    }

    @Test("episode progress round-trips through the store")
    func test_episodeProgress() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(101, .tv)
        store.record(series: series, season: 1, episode: 3, fraction: 0.4)
        #expect(store.fraction(series: series, season: 1, episode: 3) == 0.4)
        #expect(store.fraction(series: series, season: 1, episode: 4) == 0)   // untracked → 0
    }

    @Test("resumeSeconds returns the exact saved position, not fraction × runtime")
    func test_episodeResumeSeconds() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(101, .tv)
        store.record(series: series, season: 1, episode: 3, fraction: 0.4, timeSeconds: 1275)
        #expect(store.resumeSeconds(series: series, season: 1, episode: 3) == 1275)
        #expect(store.resumeSeconds(series: series, season: 1, episode: 4) == 0)   // untracked → 0
    }

    @Test("continueWatching includes a started series even when its last episode is finished")
    func test_continueWatchingSeries_includesFinished() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(101, .tv)
        let item = MediaItem(identifier: series, title: "Show", overview: "",
                             posterPath: "/p.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
        store.record(series: series, season: 1, episode: 1, fraction: 0.99, seriesItem: item)   // finished E1
        #expect(store.continueWatching().contains { $0.id == series })
    }

    private func season(_ n: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(n), seasonNumber: n, name: "", overview: "", posterPath: nil, episodeCount: episodes, airDate: nil)
    }

    // Internal, not private: `WatchProgressBackupTests.swift` extends this suite and shares it.
    func show(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "Show", overview: "", posterPath: "/p.jpg", backdropPath: nil,
                  voteAverage: 8, releaseDate: nil)
    }

    @Test("a finished episode shows as the next one once the series shape is known")
    func test_continueWatching_finishedShowsNext() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(101, .tv)
        store.noteShape(series: series, seasons: [season(1, 3), season(2, 3)], lastAired: nil, backdropPath: "/b.jpg")
        store.record(series: series, season: 1, episode: 3, fraction: 1, seriesItem: show(series))
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 2, episode: 1))
        #expect(entry?.fraction == 0)
        #expect(entry?.series.backdropPath == "/b.jpg")
    }

    /// A tracker pull writes bare watched flags and never a mark (`noteWatchedFromTracker`), and the record
    /// log turns a timeless watched bit into a flag too. So a series watched through SIMKL, or on another
    /// device, has watch state here and no mark at all. Building the row from `marks` alone dropped it while
    /// every other surface still read it as watched — the series vanished with its progress intact.
    @Test("a series watched only through tracker flags still offers its next episode")
    func test_continueWatching_fromWatchedFlagsAlone() async {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(95396, .tv)
        store.noteShape(series: series, seasons: [season(1, 6)], lastAired: nil, backdropPath: "/b.jpg")
        store.noteWatchedFromTracker((1...4).map { (series: series, coord: EpisodeCoord(season: 1, episode: $0)) })
        #expect(store.marks.isEmpty, "a tracker pull writes flags, not marks")
        #expect(store.continueWatching().isEmpty, "and a flag carries no name, so it can't be shown yet")

        // Built inline: `resolveDisplay` is @Sendable and can't capture a main-actor helper.
        store.resolveDisplay = { id in
            MediaItem(identifier: id, title: "Veronika", overview: "", posterPath: "/v.jpg",
                      backdropPath: nil, voteAverage: 7.6, releaseDate: nil)
        }
        await store.hydrateMissingContinueDisplay()
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.series.title == "Veronika")
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 5), "next after the furthest watched episode")

        store.noteWatchedFromTracker((5...6).map { (series: series, coord: EpisodeCoord(season: 1, episode: $0)) })
        #expect(store.continueWatching().isEmpty, "and it leaves once the flags reach the last aired episode")
    }

    /// The 0.02 floor suppresses a barely-started mark as a *resume*; it must not take the series out of the
    /// row when flags carry it further. Opening S1E5 for two seconds emptied the row for a series the trackers
    /// say is watched to S1E4.
    @Test("a barely-started episode still shows as next-up when flags carry the series further")
    func test_continueWatching_barelyStartedMarkFallsBackToFlags() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(95396, .tv)
        store.noteShape(series: series, seasons: [season(1, 6)], lastAired: nil, backdropPath: nil)
        store.noteWatchedFromTracker((1...4).map { (series: series, coord: EpisodeCoord(season: 1, episode: $0)) })
        store.record(series: series, season: 1, episode: 5, fraction: 0.01, seriesItem: show(series))
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 5))
        #expect(entry?.fraction == 0, "offered as next-up, not as a two-second resume")
    }

    /// A shape is noted when a series page loads, and nothing opens the page of a series watched elsewhere.
    /// Naming it is not enough: with no season layout the row cannot work out which episode comes next, and
    /// drops it — on one device that was fourteen series reported as "no episode after S1E2 in 0 seasons".
    @Test("a flag-only series gets its season layout fetched, so the row can name the next episode")
    func test_hydrateMissingShapes_notesLayoutForFlagOnlySeries() async {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(95396, .tv)
        store.noteWatchedFromTracker((1...4).map { (series: series, coord: EpisodeCoord(season: 1, episode: $0)) })
        // Built inline: both resolvers are @Sendable and cannot capture a main-actor helper.
        store.resolveDisplay = { id in
            MediaItem(identifier: id, title: "Veronika", overview: "", posterPath: "/v.jpg",
                      backdropPath: nil, voteAverage: 7.6, releaseDate: nil)
        }
        store.resolveShape = { id in
            MediaDetail(identifier: id, title: "Veronika", overview: "", tagline: nil, posterPath: "/v.jpg",
                        backdropPath: "/b.jpg", voteAverage: 7.6, releaseDate: nil, genres: [], runtime: nil,
                        status: nil, homepage: nil,
                        seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "",
                                         posterPath: nil, episodeCount: 6, airDate: nil)])
        }
        await store.hydrateMissingContinueDisplay()
        #expect(store.continueWatching().isEmpty, "named, but with no layout there is no next episode to offer")

        await store.refreshSeriesShapes()
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 5))
        #expect(entry?.series.backdropPath == "/b.jpg", "and the layout brings the backdrop the card needs")
    }

    /// E1-E4 finished, then E5 opened for two seconds. The newest mark is that E5 one, below the resume
    /// floor — so reading the newest mark alone concluded "nothing finished" and dropped a series being
    /// actively watched. The finished front is E4, and the row should offer E5.
    @Test("a barely-opened newest episode does not hide a series finished further back")
    func test_continueWatching_finishedFrontBeatsNewestMark() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(245441, .tv)
        store.noteShape(series: series, seasons: [season(1, 6)], lastAired: nil, backdropPath: nil)
        for episode in 1...4 {
            store.record(series: series, season: 1, episode: episode, fraction: 1, seriesItem: show(series))
        }
        store.record(series: series, season: 1, episode: 5, fraction: 0.01, seriesItem: show(series))
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 5))
        #expect(entry?.fraction == 0, "offered as next-up, not as a two-second resume")
    }

    /// A season watched through a tracker pull is a run of timeless flags. Starting S1E1 again plays it a second time
    /// (viewing 1), which the policy reads: the rewatch resumes instead of the flag sending the row on to S2E1.
    @Test("a part-watched rewatch resumes though a timeless watched flag sits ahead of it")
    func test_continueWatching_rewatchResumesBeforeFlag() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(95396, .tv)
        store.noteShape(series: series, seasons: [season(1, 6), season(2, 6)], lastAired: nil, backdropPath: nil)
        store.noteWatchedFromTracker((1...6).map { (series: series, coord: EpisodeCoord(season: 1, episode: $0)) })
        store.record(series: series, season: 1, episode: 1, fraction: 0.5, seriesItem: show(series))
        #expect(store.marks.values.first { $0.episode == 1 }?.viewing == 1)
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 1, episode: 1))
        #expect(entry?.fraction == 0.5)
    }

    /// A mark persisted before `viewing` existed still decodes, and reads as the first viewing.
    @Test("a mark saved without a viewing decodes as the first viewing")
    func test_mark_decodesWithoutViewing() throws {
        let json = Data("""
        {"type":"tv","id":1,"season":1,"episode":1,"fraction":0.5,"updatedAt":0,"title":"","voteAverage":0,
         "timeSeconds":0}
        """.utf8)
        let mark = try JSONDecoder().decode(EpisodeProgressStore.Mark.self, from: json)
        #expect(mark.viewing == nil)
    }

    /// An autoplay ran on through S2E2 unwatched; the viewer went back and rewatched S2E1. The row follows
    /// what was watched last: S2E1 while it is in progress, then S2E2 — not S2E3 after the autoplayed one.
    @Test("a rewatch is continued from itself, not from a later episode an autoplay finished")
    func test_continueWatching_followsTheLastFinish() {
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                                         now: { clock })
        let series = MediaIdentifier(62097, .tv)
        store.noteShape(series: series, seasons: [season(1, 10), season(2, 6)], lastAired: nil, backdropPath: nil)
        for episode in 1...2 {
            store.record(series: series, season: 2, episode: episode, fraction: 1, seriesItem: show(series))
            clock += 3600
        }
        store.record(series: series, season: 2, episode: 1, fraction: 0.3, seriesItem: show(series))
        var entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 2, episode: 1), "the rewatch in progress resumes")
        #expect(entry?.fraction == 0.3)

        clock += 3600
        store.record(series: series, season: 2, episode: 1, fraction: 1, seriesItem: show(series))
        entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 2, episode: 2), "then the episode after it")
    }

    /// A layout is recorded when a series page loads, so a series finished and never reopened keeps one that
    /// ends at the episode watched last. The row asks "what comes after S1E6?", the stale layout answers
    /// "nothing", and a second season could never bring the series back.
    @Test("a caught-up series returns to the row once a new season appears")
    func test_refreshSeriesShapes_picksUpANewSeason() async {
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                                         now: { clock })
        let series = MediaIdentifier(245441, .tv)
        store.noteShape(series: series, seasons: [season(1, 6)], lastAired: nil, backdropPath: nil)
        for episode in 1...6 {
            store.record(series: series, season: 1, episode: episode, fraction: 1, seriesItem: show(series))
        }
        #expect(store.continueWatching().isEmpty, "caught up, on the layout it knows")

        // Built inline: the resolver is @Sendable and cannot capture a main-actor helper.
        store.resolveShape = { id in
            MediaDetail(identifier: id, title: "Show", overview: "", tagline: nil, posterPath: "/p.jpg",
                        backdropPath: nil, voteAverage: 8, releaseDate: nil, genres: [], runtime: nil,
                        status: nil, homepage: nil,
                        seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "",
                                         posterPath: nil, episodeCount: 6, airDate: nil),
                                  Season(id: TMDBID(2), seasonNumber: 2, name: "", overview: "",
                                         posterPath: nil, episodeCount: 8, airDate: nil)])
        }
        // Nothing is announced for this series, so its layout is only re-asked occasionally. Stand past that.
        clock = clock.addingTimeInterval(EpisodeProgressStore.announcementInterval + 1)
        await store.refreshSeriesShapes()
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 2, episode: 1), "the new season brings it back")
    }

    /// When TMDB has said when the next episode is due there is nothing to guess at: asking before that date
    /// spends a request to be told what we already know.
    @Test("a series waiting on an announced date is not asked again until the date comes")
    func test_refreshSeriesShapes_waitsForTheAnnouncedDate() async {
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                                         now: { clock })
        let series = MediaIdentifier(245441, .tv)
        store.noteShape(series: series, seasons: [season(1, 6)], lastAired: nil, backdropPath: nil,
                        nextAirDate: clock.addingTimeInterval(7 * 24 * 60 * 60))
        for episode in 1...6 {
            store.record(series: series, season: 1, episode: episode, fraction: 1, seriesItem: show(series))
        }
        // Built inline: the resolver is @Sendable and cannot capture a main-actor helper.
        store.resolveShape = { id in
            MediaDetail(identifier: id, title: "Show", overview: "", tagline: nil, posterPath: nil,
                        backdropPath: nil, voteAverage: 8, releaseDate: nil, genres: [], runtime: nil,
                        status: nil, homepage: nil,
                        seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "",
                                         posterPath: nil, episodeCount: 6, airDate: nil),
                                  Season(id: TMDBID(2), seasonNumber: 2, name: "", overview: "",
                                         posterPath: nil, episodeCount: 8, airDate: nil)])
        }
        await store.refreshSeriesShapes()
        #expect(store.continueWatching().isEmpty, "the announced date has not come, so TMDB is not asked again")

        clock = clock.addingTimeInterval(8 * 24 * 60 * 60)
        await store.refreshSeriesShapes()
        let entry = store.continueWatching().first { $0.id == series }
        #expect(entry?.coord == EpisodeCoord(season: 2, episode: 1), "and once it passes, the series returns")
    }

    @Test("a series watched up to its newest aired episode leaves Continue Watching")
    func test_continueWatching_caughtUpDrops() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(101, .tv)
        store.noteShape(series: series, seasons: [season(1, 8)], lastAired: EpisodeCoord(season: 1, episode: 4),
                        backdropPath: nil)
        store.record(series: series, season: 1, episode: 4, fraction: 1, seriesItem: show(series))
        #expect(store.continueWatching().isEmpty)
        // …and the finale of a finished show too.
        store.noteShape(series: series, seasons: [season(1, 8)], lastAired: nil, backdropPath: nil)
        store.record(series: series, season: 1, episode: 8, fraction: 1, seriesItem: show(series))
        #expect(store.continueWatching().isEmpty)
    }

    @Test("a dismissed series stays out until it is played again")
    func test_continueWatching_dismiss() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                                         now: { clock })
        let series = MediaIdentifier(101, .tv)
        store.record(series: series, season: 1, episode: 2, fraction: 0.4, seriesItem: show(series))
        clock += 10
        store.dismiss(series)
        #expect(store.continueWatching().isEmpty)
        #expect(!store.isWatched(series: series, season: 1, episode: 2), "dismissing never marks watched")
        clock += 10
        store.record(series: series, season: 1, episode: 2, fraction: 0.5, seriesItem: show(series))
        #expect(store.continueWatching().contains { $0.id == series })
    }

    @Test("an old watched episode stays watched past 500 newer marks, and un-watching it still works")
    func test_eviction_keepsWatched() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                                         now: { clock })
        let old = MediaIdentifier(1, .tv)
        store.markEpisode(series: old, season: 1, episode: 1, watched: true)
        let long = MediaIdentifier(2, .tv)
        for episode in 1...500 {
            clock += 1
            store.markEpisode(series: long, season: 1, episode: episode, watched: true)
        }
        #expect(store.isWatched(series: old, season: 1, episode: 1))
        #expect(store.fraction(series: old, season: 1, episode: 1) == 1)
        store.markEpisode(series: old, season: 1, episode: 1, watched: false)
        #expect(!store.isWatched(series: old, season: 1, episode: 1))
    }

    @Test("library progressFraction reflects in-progress only (cleared once watched)")
    func test_libraryProgressFraction() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let id = MediaIdentifier(550, .movie)
        await model.updateProgress(id, to: 0.5)
        #expect(model.progressFraction(for: id) == 0.5)
        await model.updateProgress(id, to: 0.99)   // >= 95% → watched, not in-progress
        #expect(model.progressFraction(for: id) == nil)
    }

    @Test("a bare watchlist record (poster-less, from a pull) is hidden then hydrated with display")
    func test_watchlist_hydratesBareRecord() async {
        let store = InMemoryLibraryStore()
        let id = MediaIdentifier(603, .movie)
        // A tracker pull stores a record from the tmdb id alone — no title/poster.
        try? await store.upsert(LibraryStateMachine.addToWatchlist(
            LibraryRecord(id: id, addedAt: .distantPast, at: .distantPast), at: .distantPast))
        let model = LibraryModel(store: store)
        model.resolveDisplay = { _ in
            MediaItem(identifier: id, title: "The Matrix", overview: "", posterPath: "/m.jpg",
                      backdropPath: nil, voteAverage: 8, releaseDate: nil)
        }

        await model.refresh()
        #expect(model.watchlist.isEmpty)   // bare → hidden, not shown as a nameless placeholder
        // Hydration is a background task plus a re-refresh, so wait for the RESULT rather than for a
        // fixed 100 ms: under a loaded test run that sleep was occasionally short, and the suite failed
        // on machine speed rather than on anything about the library.
        let hydrated = { model.watchlist.contains { $0.id == id && $0.posterPath == "/m.jpg" && $0.title == "The Matrix" } }
        let deadline = Date().addingTimeInterval(5)
        while !hydrated(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(hydrated())
    }
}

/// AUD-05 — per-episode mark watched/unwatched.
@MainActor
@Suite("Episode mark watched")
struct EpisodeMarkTests {
    @Test("markEpisode toggles the rollup watched/unwatched")
    func test_episode_markWatchedToggles() {
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let series = MediaIdentifier(101, .tv)
        store.markEpisode(series: series, season: 1, episode: 3, watched: true)
        #expect(store.isWatched(series: series, season: 1, episode: 3))
        store.markEpisode(series: series, season: 1, episode: 3, watched: false)
        #expect(!store.isWatched(series: series, season: 1, episode: 3))
        #expect(store.fraction(series: series, season: 1, episode: 3) == 0)   // forgotten
    }
}
