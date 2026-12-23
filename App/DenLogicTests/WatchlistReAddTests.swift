import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// A finished series the viewer puts back on the watchlist is the newest thing on it: first on the TV's and the
/// phone's Watchlist, and first in the list an assistant reads, with its episodes still seen. The title's `addedAt` is
/// the first time it entered the library (every merge keeps the earliest), so it cannot say when it was listed again.
/// Taken off the watchlist again, it stays watched: its episodes are still seen and the title is not tombstoned.
@MainActor
@Suite("A finished series added to the watchlist again, and taken off it")
struct WatchlistReAddTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var now: Date {
            get { lock.withLock { date } }
            set { lock.withLock { date = newValue } }
        }
    }

    /// The TV's library on its own household at den-edge, with an assistant that may read it.
    private struct Rig: SQLiteBackedTestFixture {
        let root: URL
        let defaults: UserDefaults
        let name: String
        let clock: Clock
        let library: LibraryModel
        let episodes: EpisodeProgressStore
        let edge: LogEdge
        let keys: LibraryWire.Keys
        let sync: LibraryLogSync

        var sqliteFixtureOwners: [AnyObject] { [library, episodes, sync] }

        var retireSQLiteFixture: () async -> Void {
            { [sync] in
                await sync.retireTestFixtureWork()
            }
        }

        var removeSQLiteFixture: () throws -> Void {
            let root = root
            let defaults = defaults
            let name = name
            return {
                defer { defaults.removePersistentDomain(forName: name) }
                try removeSQLiteFixtureRoot(root)
            }
        }
    }

    private let series = MediaIdentifier(84773, .tv)
    private let grant = "d7047d7faa4c6f77e1919c132bb6bd9f"
    private let readKey = Data(repeating: 0x42, count: 32)
    private let libraryKey = Data(repeating: 0x55, count: 32)

    private func item(_ id: MediaIdentifier, _ title: String) -> MediaItem {
        MediaItem(identifier: id, title: title, overview: "", posterPath: "/\(id.id.rawValue).jpg", backdropPath: nil,
                  voteAverage: 7, releaseDate: nil)
    }

    private func rig() async throws -> Rig {
        let name = "watchlist-readd-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let clock = Clock(Date(timeIntervalSince1970: 1_728_163_241))   // 2024-10-05, when it entered the library
        let library = LibraryModel(store: InMemoryLibraryStore(), now: { clock.now })
        let episodes = EpisodeProgressStore(defaults: defaults)
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: libraryKey))
        let secure = InMemorySecureStore()
        _ = secure.set(libraryKey.base64EncodedString(), for: .libraryKey)
        let edge = LogEdge()
        let read = try LibraryWire.seal(.settings(SplitHouseholdPlaybackTests.readRow(grant: grant, key: readKey)),
                                        keys: keys)
        edge.serve(keys.id, k: read.k, v: read.v)
        edge.setWireMinimum(keys.id, LibraryDocument.format)
        let sync = LibraryLogSync(library: library, episodes: episodes, http: edge,
                                  statePath: root.appendingPathComponent("state.sqlite").path,
                                  secure: secure, defaults: defaults)
        await sync.sync()
        return Rig(root: root, defaults: defaults, name: name, clock: clock, library: library, episodes: episodes,
                   edge: edge, keys: keys, sync: sync)
    }

    /// The series as the viewer's library holds it: listed in 2024, its second season watched that autumn, marked
    /// watched an hour before `now` by Detail's old rollup; and three films listed last month.
    private func seedViewersLibrary(_ rig: Rig, now: Date) async {
        await rig.library.addToWatchlist(item(series, "The Rings of Power"))
        for episode in 1...6 {
            _ = rig.episodes.markEpisode(series: series, season: 2, episode: episode, watched: true,
                                         asOf: rig.clock.now.addingTimeInterval(Double(episode) * 3600))
        }
        rig.clock.now = now.addingTimeInterval(-3600)
        await rig.library.markWatched(series)
        for (offset, id) in [9001, 9002, 9003].enumerated() {
            rig.clock.now = now.addingTimeInterval(-86_400 * Double(30 - offset))
            await rig.library.addToWatchlist(item(MediaIdentifier(id, .movie), "Film \(id)"))
        }
        await rig.sync.sync()
    }

    @Test("the assistant's add puts it first on the watchlist, on the TV and in the projection, its episodes still seen")
    func reAddedSeriesIsNewest() async throws {
        try await withRetiredSQLiteFixture({ try await rig() }) { rig in
        let now = Date()
        await seedViewersLibrary(rig, now: now)

        // What the drainer runs for the assistant's `watchlist_add`, as of the request.
        rig.clock.now = now
        rig.library.resolveDisplay = { id in
            MediaItem(identifier: id, title: "The Rings of Power", overview: "", posterPath: "/p.jpg",
                      backdropPath: nil, voteAverage: 7, releaseDate: nil)
        }
        let path = AssistantTapPath(library: rig.library, episodes: rig.episodes)
        #expect(await path.perform(.watchlistAdd(WireTitle(type: .tv, id: series.id.rawValue)),
                                   at: now.addingTimeInterval(-2)) != nil)
        await rig.sync.sync()
        await rig.library.refresh()

        let library = rig.library
        #expect(library.isInWatchlist(series))
        #expect(library.watchlist.first?.id == series,
                "the Watchlist rows: \(library.watchlist.map(\.id.id.rawValue))")
        let presented = LibraryCollectionPresentation.records(library.watchlist, sort: .recent)
        #expect(presented.first?.id == series, "the phone's Recent order: \(presented.map(\.id.id.rawValue))")

        let publisher = try #require(await rig.sync.assistantPublisher())
        await publisher.publish()
        let put = try #require(rig.edge.assistant.last { $0.method == "PUT" }, "nothing was published")
        let view = try SplitHouseholdPlaybackTests.openProjection(try #require(put.body), key: readKey,
                                                                  library: rig.keys.id, grant: grant)
        let titles = try #require(view["titles"] as? [[Any]])
        func isSeries(_ row: [Any]) -> Bool {
            guard let index = row.first as? Int, titles.indices.contains(index) else { return false }
            return titles[index].first as? String == "tv" && titles[index].last as? Int == series.id.rawValue
        }
        let watchlist = try #require(view["watchlist"] as? [[Any]])
        #expect(watchlist.count == 4)
        // den-core orders the assistant's watchlist, by when each title was listed.
        #expect(watchlist.first.map(isSeries) == true, "the assistant's watchlist, newest first: \(watchlist)")
        let seen = try #require(view["seen"] as? [[Any]])
        #expect(seen.filter(isSeries).count == 6, "its episodes are still seen")
        }
    }

    /// The assistant's projection as the TV publishes it: whether each list holds the title `id`.
    private func published(_ rig: Rig, _ id: MediaIdentifier) async throws -> (listed: Bool, seen: Int) {
        let publisher = try #require(await rig.sync.assistantPublisher())
        await publisher.publish()
        let put = try #require(rig.edge.assistant.last { $0.method == "PUT" }, "nothing was published")
        let view = try SplitHouseholdPlaybackTests.openProjection(try #require(put.body), key: readKey,
                                                                  library: rig.keys.id, grant: grant)
        let titles = try #require(view["titles"] as? [[Any]])
        func isTitle(_ row: [Any]) -> Bool {
            guard let index = row.first as? Int, titles.indices.contains(index) else { return false }
            return titles[index].first as? String == id.mediaType.rawValue && titles[index].last as? Int == id.id.rawValue
        }
        let watchlist = try #require(view["watchlist"] as? [[Any]])
        let seen = try #require(view["seen"] as? [[Any]])
        return (watchlist.contains(where: isTitle), seen.filter(isTitle).count)
    }

    /// The series after it was taken off the watchlist: off it, not tombstoned, its six episodes seen on the TV, in its
    /// Watched history and in the assistant's `seen`.
    private func expectStillWatched(_ rig: Rig) async throws {
        await rig.sync.sync()
        await rig.library.refresh()
        #expect(!rig.library.isInWatchlist(series))
        #expect(rig.library.record(series)?.isActive == true, "not tombstoned")
        for episode in 1...6 {
            #expect(rig.episodes.isWatched(series: series, season: 2, episode: episode), "S2E\(episode) still seen")
        }
        // The Watchlist screen's Watched grid, as the TV projects it.
        let input = WatchedProjector.Input(episodes: rig.episodes, library: rig.library, sequence: 1)
        let history = try #require(await WatchedProjector().update(input)?.watched).collections.episodeHistory
        #expect(history.contains { $0.id == series && $0.watchedEpisodes == 6 }, "in Watched: \(history.map(\.id))")
        let projection = try await published(rig, series)
        #expect(!projection.listed)
        #expect(projection.seen == 6, "its episodes are still seen")
    }

    @Test("taken off the watchlist on the TV, it keeps its seen episodes")
    func removedOnTheTVStaysWatched() async throws {
        try await withRetiredSQLiteFixture({ try await rig() }) { rig in
        let now = Date()
        await seedViewersLibrary(rig, now: now)
        rig.clock.now = now
        await rig.library.addToWatchlist(item(series, "The Rings of Power"))
        rig.clock.now = now.addingTimeInterval(60)
        await rig.library.toggleWatchlist(item(series, "The Rings of Power"))
        try await expectStillWatched(rig)
        }
    }

    @Test("taken off the watchlist by the assistant, it keeps its seen episodes")
    func removedByTheAssistantStaysWatched() async throws {
        try await withRetiredSQLiteFixture({ try await rig() }) { rig in
        let now = Date()
        await seedViewersLibrary(rig, now: now)
        rig.clock.now = now
        await rig.library.addToWatchlist(item(series, "The Rings of Power"))
        await rig.sync.sync()
        rig.clock.now = now.addingTimeInterval(60)
        let path = AssistantTapPath(library: rig.library, episodes: rig.episodes)
        _ = await path.perform(.watchlistRemove(WireTitle(type: .tv, id: series.id.rawValue)), at: rig.clock.now)
        try await expectStillWatched(rig)
        }
    }

    @Test("a watched film listed again and taken off by the assistant is watched, with its play")
    func removedFilmStaysWatched() async throws {
        try await withRetiredSQLiteFixture({ try await rig() }) { rig in
        let film = MediaIdentifier(9010, .movie)
        let now = Date()
        rig.clock.now = now.addingTimeInterval(-86_400)
        await rig.library.markWatched(film)
        await rig.sync.sync()
        rig.clock.now = now
        await rig.library.addToWatchlist(item(film, "Film 9010"))
        await rig.sync.sync()
        let path = AssistantTapPath(library: rig.library, episodes: rig.episodes)
        _ = await path.perform(.watchlistRemove(WireTitle(type: .movie, id: film.id.rawValue)),
                               at: now.addingTimeInterval(60))
        #expect(!rig.library.isInWatchlist(film))
        #expect(rig.library.record(film)?.isActive == true, "not tombstoned")
        // den-core's `watchlist_remove` puts the film back to watched, since it still shows its play.
        await rig.sync.sync()
        await rig.sync.sync()
        await rig.library.refresh()
        #expect(rig.library.isWatched(film))
        #expect(rig.library.watched.contains { $0.id == film }, "in Watched")
        let projection = try await published(rig, film)
        #expect(!projection.listed)
        #expect(projection.seen == 1, "its play is still seen")
        }
    }
}
