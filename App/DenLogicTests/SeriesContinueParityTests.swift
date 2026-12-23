import DenKit
import Foundation
import Observation
import Testing
@testable import Den

/// The title page, a remote play and the Continue Watching row name one episode for a series. They used to ask two
/// questions: the row den-core's `continue_entry`, the page and a remote play `continue_target` from the episode
/// played last. The second could not see a series watched only through tracker flags (no mark, so it started at
/// S1E1), and it resumed a mark opened for a second after a later finish rather than moving on from the finish.
@MainActor
@Suite("Series Continue: one path")
struct SeriesContinueParityTests {
    private static let series = MediaIdentifier(900, .tv)

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var value: Bool { lock.withLock { raised } }
        func set() { lock.withLock { raised = true } }
    }

    private static func date(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_750_000_000 + seconds) }

    private static func season(_ number: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(number), seasonNumber: number, name: "", overview: "", posterPath: nil,
               episodeCount: episodes, airDate: nil)
    }

    private static let detail = MediaDetail(identifier: series, title: "Show", overview: "", tagline: nil,
                                            posterPath: "/p.jpg", backdropPath: nil, voteAverage: 8,
                                            releaseDate: nil, genres: [], runtime: nil, status: nil, homepage: nil,
                                            seasons: [season(1, 8), season(2, 8)])

    enum History: String, CaseIterable, CustomTestStringConvertible {
        /// S1E1–E4 seen through a tracker pull: watched flags, no mark.
        case trackerFlagsOnly
        /// S1E4 finished, then S1E1 opened for a moment — a mark below the resume floor, newer than the finish.
        case belowFloorMarkAfterFinish
        var testDescription: String { rawValue }
    }

    private static func store(_ history: History) throws -> EpisodeProgressStore {
        let store = EpisodeProgressStore(defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")),
                                         now: { date(1_000) })
        store.noteShape(MediaDetail(identifier: series, title: "Show", overview: "", tagline: nil, posterPath: "/p.jpg",
                                    backdropPath: nil, voteAverage: 8, releaseDate: nil, genres: [], runtime: nil,
                                    status: nil, homepage: nil, seasons: [season(1, 8), season(2, 8)],
                                    lastEpisodeToAir: EpisodeCoord(season: 2, episode: 8)))
        switch history {
        case .trackerFlagsOnly:
            store.noteWatchedFromTracker((1...4).map { (series, EpisodeCoord(season: 1, episode: $0)) })
        case .belowFloorMarkAfterFinish:
            for episode in 1...4 {
                store.record(series: series, season: 1, episode: episode, fraction: 1, at: date(Double(episode) * 100))
            }
            store.record(series: series, season: 1, episode: 1, fraction: 0.01, at: date(900))
        }
        return store
    }

    private static func projection(_ store: EpisodeProgressStore) async -> WatchedProjection {
        let library = LibraryModel(store: InMemoryLibraryStore([]))
        await library.refresh()
        return WatchedProjection(episodes: store, library: library)
    }

    private static func rowEntry(_ projection: WatchedProjection) async -> EpisodeProgressStore.Entry? {
        for case .episode(let entry) in await projection.continueItems(mediaType: .tv) where entry.id == series {
            return entry
        }
        return nil
    }

    @Test("the title page and a remote play offer the episode the row shows", arguments: History.allCases)
    func pageAndRemoteFollowTheRow(_ history: History) async throws {
        let projection = await Self.projection(try Self.store(history))
        let row = try #require(await Self.rowEntry(projection), "the row offers the series")
        #expect(row.coord == EpisodeCoord(season: 1, episode: 5), "on from the furthest finished episode")

        let entry = projection.continueEntry(Self.series)
        let page = DetailView.nextUp(Self.detail, entry: entry)
        #expect(page == (row.coord.season, row.coord.episode), "Play and Sources")
        let hero = try #require(entry.map(DetailView.continueTarget))
        #expect(hero.episode == row.coord && hero.kind == .next, "the Continue hero")
        let remote = AppModel.remoteEpisode(season: nil, episode: nil, continuing: entry?.coord,
                                            seasons: Self.detail.seasons, lastAired: Self.detail.lastEpisodeToAir)
        #expect(remote == (row.coord.season, row.coord.episode), "Play on TV")
    }

    @Test("a series the row has no entry for starts at its first aired episode")
    func noEntryStartsAtTheBeginning() async throws {
        let store = try Self.store(.trackerFlagsOnly)
        store.dismiss(Self.series)
        let projection = await Self.projection(store)
        #expect(await Self.rowEntry(projection) == nil, "dismissed from the row")
        #expect(projection.continueEntry(Self.series) == nil)
        #expect(DetailView.nextUp(Self.detail, entry: nil) == (1, 1))
    }

    @Test("the page's entry follows the row as an episode finishes, and only its own series redraws it")
    func entryFollowsTheRow() async throws {
        let store = try Self.store(.trackerFlagsOnly)
        let projection = await Self.projection(store)
        _ = await Self.rowEntry(projection)

        let fired = Flag()
        _ = withObservationTracking { projection.continueEntry(Self.series) } onChange: { fired.set() }
        store.record(series: MediaIdentifier(901, .tv), season: 1, episode: 1, fraction: 0.5, at: Self.date(950))
        _ = await projection.continueItems()
        #expect(!fired.value, "another series' save leaves the page alone")

        store.record(series: Self.series, season: 1, episode: 5, fraction: 1, at: Self.date(990))
        _ = await projection.continueItems()
        #expect(fired.value)
        #expect(projection.continueEntry(Self.series)?.coord == EpisodeCoord(season: 1, episode: 6))
    }
}
