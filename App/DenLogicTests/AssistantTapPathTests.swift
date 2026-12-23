import DenKit
import Foundation
import SQLite3
import Testing
@testable import Den

/// An accepted assistant request goes through the entry points a tap uses, as of the request's own time
/// (den-spec wire/assistant-v1.md §6).
@MainActor
@Suite("Assistant tap path")
struct AssistantTapPathTests {
    @MainActor
    private final class Authority {
        var isCurrent = true
    }

    private let film = WireTitle(type: .movie, id: 550)
    private let series = WireTitle(type: .tv, id: 1399)
    /// "Now" for the app; the request is older.
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let requestAt = Date(timeIntervalSince1970: 1_789_999_940.5)

    private struct Rig {
        let path: AssistantTapPath
        let library: LibraryModel
        let episodes: EpisodeProgressStore

        var pathAndLibrary: (AssistantTapPath, LibraryModel) { (path, library) }
        var pathAndEpisodes: (AssistantTapPath, EpisodeProgressStore) { (path, episodes) }
    }

    private final class FailingStore: LibraryStore, @unchecked Sendable {
        let held: LibraryRecord?

        init(_ held: LibraryRecord? = nil) { self.held = held }

        func item(_ id: MediaIdentifier) async -> LibraryRecord? { held?.id == id ? held : nil }
        func upsert(_ item: LibraryRecord) async throws { throw LibraryStoreError() }
        func allActive() async -> [LibraryRecord] { held.map { [$0] } ?? [] }
        func allIncludingTombstones() async -> [LibraryRecord] { held.map { [$0] } ?? [] }
        func watchlist() async -> [LibraryRecord] { [] }
        func continueWatching() async -> [LibraryRecord] { [] }
        func revision() async -> Int? { nil }
        func durableRevision() async -> Int? { nil }
    }

    private actor DisplayGate {
        private var started = false
        private var startWaiter: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?

        func resolve(_ item: MediaItem) async -> MediaItem? {
            started = true
            startWaiter?.resume()
            startWaiter = nil
            await withCheckedContinuation { release = $0 }
            return item
        }

        func waitUntilStarted() async {
            guard !started else { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func resume() {
            release?.resume()
            release = nil
        }
    }

    private func rig() -> Rig {
        let library = LibraryModel(store: InMemoryLibraryStore(), now: { Date(timeIntervalSince1970: 1_790_000_000) })
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        let item = { @Sendable (id: MediaIdentifier) in
            MediaItem(identifier: id, title: id.mediaType == .movie ? "Fight Club" : "Game of Thrones", overview: "",
                      posterPath: "/p.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
        }
        library.resolveDisplay = { item($0) }
        episodes.resolveDisplay = { item($0) }
        return Rig(path: AssistantTapPath(library: library, episodes: episodes), library: library, episodes: episodes)
    }

    @Test("a watchlist add lands on the watchlist stamped at the request's time, and names the title")
    func test_add() async throws {
        let (path, library) = rig().pathAndLibrary
        let performed = await path.perform(.watchlistAdd(film), at: requestAt)
        #expect(performed == AssistantPerformed(title: "Fight Club"))
        await library.refresh()
        let record = try #require(library.record(MediaIdentifier(550, .movie)))
        #expect(record.status.value == .watchlist)
        #expect(record.status.at == requestAt, "stamped as of the request, not as of the TV's clock")
    }

    @Test("a request older than a change made since does not override it")
    func test_laterChangeStands() async throws {
        let (path, library) = rig().pathAndLibrary
        let id = MediaIdentifier(550, .movie)
        await library.markWatched(id)   // the person's own tap, at the TV's clock — after the request
        _ = await path.perform(.watchlistRemove(film), at: requestAt)
        _ = await path.perform(.seen(film, value: false, season: nil, episode: nil), at: requestAt)
        await library.refresh()
        #expect(library.isWatched(id), "the later Seen stands")
        #expect(library.record(id) != nil, "and the older removal did not delete it")
    }

    @Test("rate sets and clears the reaction")
    func test_rate() async {
        let (path, library) = rig().pathAndLibrary
        let id = MediaIdentifier(550, .movie)
        #expect(await path.perform(.rate(film, .love), at: requestAt) != nil)
        await library.refresh()
        #expect(library.reaction(for: id) == .love)
        _ = await path.perform(.rate(film, nil), at: requestAt.addingTimeInterval(10))
        await library.refresh()
        #expect(library.reaction(for: id) == nil)
    }

    @Test("an episode is marked through the episode store, and only when it isn't already later")
    func test_episode() async {
        let (path, episodes) = rig().pathAndEpisodes
        let id = MediaIdentifier(1399, .tv)
        #expect(await path.perform(.seen(series, value: true, season: 1, episode: 2), at: requestAt) != nil)
        #expect(episodes.isWatched(series: id, season: 1, episode: 2))
        // The person marks it unseen later; an older "seen" request must not bring it back.
        episodes.markEpisode(series: id, season: 1, episode: 2, watched: false)
        _ = await path.perform(.seen(series, value: true, season: 1, episode: 2), at: requestAt)
        #expect(!episodes.isWatched(series: id, season: 1, episode: 2))
    }

    @Test("a title that can't be named offline can't be added: the request stays queued")
    func test_unresolvable() async {
        let (path, library) = rig().pathAndLibrary
        library.resolveDisplay = { _ in nil }
        #expect(await path.perform(.watchlistAdd(film), at: requestAt) == nil)
        #expect(await path.perform(.rate(film, .like), at: requestAt) == nil)
    }

    @Test("unseen on a series with no season layout waits rather than clearing only the flag")
    func test_unseenNeedsTheLayout() async {
        let (path, episodes) = rig().pathAndEpisodes
        episodes.resolveShape = { _ in nil }
        #expect(await path.perform(.seen(series, value: false, season: nil, episode: nil), at: requestAt) == nil)
    }

    @Test("seen on a series with no season layout stays queued and writes no bare flag")
    func test_seenNeedsTheLayout() async {
        let rig = rig()
        rig.episodes.resolveShape = { _ in nil }
        #expect(await rig.path.perform(.seen(series, value: true, season: nil, episode: nil), at: requestAt) == nil)
        #expect(!rig.library.isWatched(MediaIdentifier(1399, .tv)))
    }

    @Test("every library mutation reports a storage refusal instead of claiming it was performed")
    func test_storageRefusals() async {
        let fixedNow = now
        let id = MediaIdentifier(550, .movie)
        let item = MediaItem(identifier: id, title: "Fight Club", overview: "", posterPath: "/p.jpg",
                             backdropPath: nil, voteAverage: 8, releaseDate: nil)
        let base = LibraryRecord(id: id, addedAt: now, title: item.title, posterPath: item.posterPath,
                                 at: .distantPast)
        let listed = LibraryStateMachine.addToWatchlist(base, at: now)
        let watched = LibraryStateMachine.markWatched(base, at: now)
        let cases: [(AssistantAction, LibraryRecord?)] = [
            (.watchlistAdd(film), nil),
            (.watchlistRemove(film), listed),
            (.rate(film, .love), nil),
            (.seen(film, value: true, season: nil, episode: nil), nil),
            (.seen(film, value: false, season: nil, episode: nil), watched),
        ]
        for (action, held) in cases {
            let library = LibraryModel(store: FailingStore(held), now: { fixedNow })
            library.resolveDisplay = { _ in item }
            let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID())")!)
            let path = AssistantTapPath(library: library, episodes: episodes)
            #expect(await path.perform(action, at: now.addingTimeInterval(10)) == nil,
                    Comment(rawValue: "\(action)"))
            #expect(library.lastError != nil, Comment(rawValue: "\(action)"))
        }
    }

    @Test("authority replacement while title resolution is suspended performs and acknowledges nothing")
    func test_authorityReplacementDuringResolution() async {
        let id = MediaIdentifier(550, .movie)
        let item = MediaItem(identifier: id, title: "Fight Club", overview: "", posterPath: "/p.jpg",
                             backdropPath: nil, voteAverage: 8, releaseDate: nil)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let episodes = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID())")!)
        let gate = DisplayGate()
        library.resolveDisplay = { _ in await gate.resolve(item) }
        let authority = Authority()
        let path = AssistantTapPath(library: library, episodes: episodes, isCurrent: { authority.isCurrent })
        let operation = Task { await path.perform(.watchlistAdd(film), at: requestAt) }
        await gate.waitUntilStarted()
        authority.isCurrent = false
        await gate.resume()

        #expect(await operation.value == nil)
        #expect(await library.store.item(id) == nil)
    }

    @Test("a refused title commit rolls the series episode half back before Retry")
    func test_failedCascadeRollsBackEpisodesBeforeRetry() async throws {
        let defaultsName = "den.test.\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "den-assistant") {
                UserDefaults.standard.removePersistentDomain(forName: defaultsName)
            }
        }, operation: { fixture in
        let fixedNow = now
        let root = fixture.root
        let libraryPath = root.appendingPathComponent("library.sqlite").path
        let episodePath = root.appendingPathComponent("episodes.sqlite").path
        let libraryStore = try SQLiteLibraryStore(path: libraryPath)
        fixture.observe(libraryStore)
        let library = LibraryModel(store: libraryStore, now: { fixedNow })
        let episodes = EpisodeProgressStore(path: episodePath, defaults: UserDefaults(suiteName: defaultsName)!)
        fixture.observe(episodes)
        let id = MediaIdentifier(1399, .tv)
        let item = MediaItem(identifier: id, title: "Game of Thrones", overview: "", posterPath: "/p.jpg",
                             backdropPath: nil, voteAverage: 8, releaseDate: nil)
        let detail = MediaDetail(identifier: id, title: item.title, overview: "", tagline: nil,
                                 posterPath: item.posterPath, backdropPath: nil, voteAverage: 8,
                                 releaseDate: nil, genres: [], runtime: nil, status: nil, homepage: nil,
                                 seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "",
                                                  posterPath: nil, episodeCount: 1, airDate: nil)])
        library.resolveDisplay = { _ in item }
        episodes.resolveShape = { _ in detail }
        let path = AssistantTapPath(library: library, episodes: episodes)

        var blocker: OpaquePointer?
        #expect(sqlite3_open(libraryPath, &blocker) == SQLITE_OK)
        defer { sqlite3_close(blocker) }
        #expect(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK)
        #expect(await path.perform(.seen(series, value: true, season: nil, episode: nil), at: requestAt) == nil)
        #expect(!episodes.isWatched(series: id, season: 1, episode: 1),
                "a title-store refusal cannot leave the episode half committed")
        #expect(await libraryStore.item(id) == nil)
        let episodeRevision = await episodes.model.durableRevision()
        #expect(episodes.trackerJournal.isEmpty, "refused work is not delivered to trackers")
        let refusedReadback = EpisodeProgressStore(path: episodePath, defaults: UserDefaults(suiteName: defaultsName)!)
        fixture.observe(refusedReadback)
        #expect(!refusedReadback.isWatched(series: id, season: 1, episode: 1),
                "reopening proves the refused episode half was rolled back durably")
        #expect(refusedReadback.trackerJournal.isEmpty)

        #expect(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
        #expect(await path.perform(.seen(series, value: true, season: nil, episode: nil), at: requestAt) != nil)
        let retriedRevision = await episodes.model.durableRevision()
        #expect(retriedRevision != episodeRevision, "Retry commits the episode intent once")
        #expect(episodes.trackerJournal.count == 1)
        #expect(await libraryStore.item(id)?.status.value == .watched)
        })
    }

    @Test("an episode SQLite refusal is retryable and persists once after recovery")
    func test_episodeStorageRefusalRecovers() async throws {
        let defaultsName = "den.test.\(UUID())"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "den-assistant-episode") {
                UserDefaults.standard.removePersistentDomain(forName: defaultsName)
            }
        }, operation: { fixture in
        let root = fixture.root
        let episodePath = root.appendingPathComponent("episodes.sqlite").path
        let defaults = UserDefaults(suiteName: defaultsName)!
        let episodes = EpisodeProgressStore(path: episodePath, defaults: defaults)
        fixture.observe(episodes)
        let library = LibraryModel(store: InMemoryLibraryStore())
        let path = AssistantTapPath(library: library, episodes: episodes)
        let id = MediaIdentifier(1399, .tv)

        var blocker: OpaquePointer?
        #expect(sqlite3_open(episodePath, &blocker) == SQLITE_OK)
        defer { sqlite3_close(blocker) }
        #expect(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK)
        let action = AssistantAction.seen(series, value: true, season: 1, episode: 2)
        #expect(await path.perform(action, at: requestAt) == nil)
        #expect(!episodes.isWatched(series: id, season: 1, episode: 2),
                "the read view follows only what the store committed")

        #expect(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
        #expect(await path.perform(action, at: requestAt) != nil)
        let reopened = EpisodeProgressStore(path: episodePath, defaults: defaults)
        fixture.observe(reopened)
        #expect(reopened.isWatched(series: id, season: 1, episode: 2))
        #expect(reopened.trackerJournal.count == 1)
        })
    }

    @Test("the notice names the assistant and the title")
    func test_notice() {
        let applied = AssistantDrainer.Applied(action: .watchlistAdd(film), client: "Claude", title: "Heat")
        #expect(AssistantNotice.text(for: applied) == "Claude added “Heat” to your watchlist")
        let nameless = AssistantDrainer.Applied(action: .seen(series, value: true, season: 1, episode: nil),
                                                client: nil, title: nil)
        #expect(AssistantNotice.text(for: nameless) == "Your assistant marked a season of a title seen")
        let play = AssistantDrainer.Applied(action: .play(film, season: nil, episode: nil), client: "Claude", title: "Heat")
        #expect(AssistantNotice.text(for: play) == "Claude is playing “Heat”")
        let trailer = AssistantDrainer.Applied(action: .playTrailer(film), client: "Claude", title: "Heat")
        #expect(AssistantNotice.text(for: trailer) == "Claude is playing the trailer for “Heat”")
        let refused = AssistantDrainer.Applied(action: .play(film, season: nil, episode: nil), client: "Claude",
                                               title: nil, refusal: "the parental limit stopped it.")
        #expect(AssistantNotice.text(for: refused) == "Claude asked to play a title, but the parental limit stopped it.")
    }
}
