@testable import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// The TV and the iPhone keep watch state in different stores, and each used to assemble the Continue Watching row
/// itself: the iPhone let a series back on through its title record and ordered series by their mark alone. Both now
/// take the row from DenKit's `ContinueWatching.row`; given the same household they must show the same row.
@MainActor
@Suite("Continue Watching row parity")
struct ContinueWatchingRowParityTests {
    private static let base = 1_790_000_000.0
    private static func at(_ offset: Int) -> Date { Date(timeIntervalSince1970: base + Double(offset)) }

    private static let resuming = MediaIdentifier(101, .tv)
    private static let next = MediaIdentifier(102, .tv)
    private static let caughtUp = MediaIdentifier(103, .tv)
    private static let noLayout = MediaIdentifier(104, .tv)
    private static let recordOnly = MediaIdentifier(105, .tv)
    private static let playedElsewhere = MediaIdentifier(106, .tv)
    private static let film = MediaIdentifier(201, .movie)
    private static let dismissedFilm = MediaIdentifier(202, .movie)

    /// Each title as the row shows it: a series with the episode it is placed at and its bar, a film by id.
    private static let expected = [
        // Last watched on another device: its library record's time, not its old mark, places it.
        "tv:106 s1e2 0.3",
        // No season layout yet: held at its finished mark, with no bar.
        "tv:104 s1e1 0.0",
        "movie:201",
        "tv:102 s1e2 0.0",
        "tv:101 s1e2 0.4",
        // Off the row: tv:103 is caught up, tv:105 is in progress only by its title record, movie:202 was dismissed.
    ]

    private static func item(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "T\(id.id.rawValue)", overview: "", posterPath: "/\(id.id.rawValue).jpg",
                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    private static func libraryRecord(_ id: MediaIdentifier, at offset: Int) -> LibraryRecord {
        LibraryRecord(id: id, status: .inProgress, progress: 0.3, timeSeconds: 600, addedAt: at(offset),
                      title: "T\(id.id.rawValue)", posterPath: "/\(id.id.rawValue).jpg", at: at(offset))
    }

    /// One series' mark in season 1.
    private struct Mark {
        let id: MediaIdentifier
        let episode: Int
        let fraction: Double
        let offset: Int
    }

    /// The series' marks, and which of them have a three-episode layout.
    private static let marks = [
        Mark(id: resuming, episode: 2, fraction: 0.4, offset: 100), Mark(id: next, episode: 1, fraction: 1, offset: 200),
        Mark(id: caughtUp, episode: 3, fraction: 1, offset: 300), Mark(id: noLayout, episode: 1, fraction: 1, offset: 400),
        Mark(id: playedElsewhere, episode: 2, fraction: 0.3, offset: 50),
    ]
    private static let laidOut: Set<MediaIdentifier> = [resuming, next, caughtUp, playedElsewhere]

    private static func library() async -> LibraryModel {
        let library = LibraryModel(store: InMemoryLibraryStore([
            libraryRecord(recordOnly, at: 500), libraryRecord(playedElsewhere, at: 600),
            libraryRecord(film, at: 250), libraryRecord(dismissedFilm, at: 350),
        ]))
        await library.refresh()
        return library
    }

    private static func season() -> Season {
        Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "", posterPath: nil, episodeCount: 3,
               airDate: nil)
    }

    private static func tvStore() throws -> EpisodeProgressStore {
        // The store's clock stands at the film's dismissal, the only write here that takes its time from the clock.
        let store = EpisodeProgressStore(defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")),
                                         now: { at(360) })
        for mark in marks {
            store.record(series: mark.id, season: 1, episode: mark.episode, fraction: mark.fraction,
                         seriesItem: item(mark.id), timeSeconds: 900, at: at(mark.offset), syncsSoon: false)
            if laidOut.contains(mark.id) {
                store.noteShape(series: mark.id, seasons: [season()], lastAired: EpisodeCoord(season: 1, episode: 3),
                                backdropPath: nil)
            }
        }
        store.dismiss(dismissedFilm)
        return store
    }

    private static func phoneStore() async throws -> EpisodeLibraryModel {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        for mark in marks {
            let id = mark.id
            _ = try await model.record(series: item(id), season: 1, episode: mark.episode, progress: mark.fraction,
                                       seconds: 900, at: at(mark.offset))
            if laidOut.contains(id) {
                _ = try await model.note(MediaDetail(
                    identifier: id, title: "T\(id.id.rawValue)", overview: "", tagline: nil, posterPath: nil,
                    backdropPath: nil, voteAverage: 7, releaseDate: nil, genres: [], runtime: 30, status: "Ended",
                    homepage: nil, seasons: [season()], lastEpisodeToAir: EpisodeCoord(season: 1, episode: 3)))
            }
        }
        _ = try await model.dismissFromContinueWatching(dismissedFilm, at: at(360))
        return model
    }

    private static func key(_ id: MediaIdentifier) -> String { "\(id.mediaType.rawValue):\(id.id.rawValue)" }

    @Test("the TV and the iPhone show the same row from the same household")
    func sameRowFromTheSameRule() async throws {
        let library = await Self.library()
        let tvStore = try Self.tvStore()
        let phoneStore = try await Self.phoneStore()

        let tv = await ContinueItem.list(episodeProgress: tvStore, library: library).map { item -> String in
            switch item {
            case .episode(let entry):
                "\(Self.key(entry.id)) s\(entry.coord.season)e\(entry.coord.episode) \(entry.fraction)"
            case .movie(let movie, _, _): Self.key(movie.identifier)
            }
        }

        let collections = await EpisodeLibraryCollections.load(library: library, episodes: phoneStore)
        let entries = Dictionary(uniqueKeysWithValues: collections.episodeContinue.map { ($0.id, $0) })
        let phone = collections.continueWatching.map { record -> String in
            guard let entry = entries[record.id] else { return Self.key(record.id) }
            let at = entry.target.episode
            return "\(Self.key(entry.id)) s\(at.season)e\(at.episode) \(entry.target.resumeFraction)"
        }

        #expect(tv == Self.expected)
        #expect(phone == Self.expected)
    }

    @Test("the TV's off-main projection shows the row the store builds")
    func projectionMatchesTheList() async throws {
        let library = await Self.library()
        let store = try Self.tvStore()
        let projection = WatchedProjection(episodes: store, library: library)
        let list = await ContinueItem.list(episodeProgress: store, library: library).map(\.id)
        #expect(await projection.continueItems().map(\.id) == list)
    }
}
