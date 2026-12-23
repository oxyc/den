import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// The TV's first library push after a relaunch. Its episode store promised no revision across launches, so every
/// launch staged the whole library — a den-core call per title and season — before it could find nothing to send.
/// The marks table now keeps its own revision, and the log trusts its saved quiet staging while that holds.
@MainActor
@Suite("TV relaunch staging", .serialized)
struct TVRelaunchStagingTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 4, count: 32)))
    private let device = "abcdef0123456789"

    @MainActor
    final class Home: SQLiteBackedTestFixture {
        let directory: URL
        let defaultsName: String
        let defaults: UserDefaults
        let edge: V4Edge
        var marksPath: String { directory.appendingPathComponent("episodes.sqlite").path }
        var libraryPath: String { directory.appendingPathComponent("library.sqlite").path }
        var statePath: String { directory.appendingPathComponent("state.sqlite").path }
        private var owners: [AnyObject] = []

        init(directory: URL, defaultsName: String, defaults: UserDefaults, edge: V4Edge) {
            self.directory = directory
            self.defaultsName = defaultsName
            self.defaults = defaults
            self.edge = edge
        }

        func observe(_ launch: Launch) {
            owners += [launch.episodes, launch.library, launch.log]
        }

        var sqliteFixtureOwners: [AnyObject] { owners }
        var retireSQLiteFixture: () async -> Void {
            { [weak self] in self?.owners.removeAll() }
        }
        var removeSQLiteFixture: () throws -> Void {
            let directory = directory
            let defaults = defaults
            let defaultsName = defaultsName
            return {
                defer { defaults.removePersistentDomain(forName: defaultsName) }
                try removeSQLiteFixtureRoot(directory)
            }
        }
    }

    /// A launch: the stores and the log opened afresh over the files the last one left.
    struct Launch {
        let episodes: EpisodeProgressStore
        let library: SQLiteLibraryStore
        let log: LibraryLog
        let reads: Reads
    }

    /// The TV's episode bridge, counting the whole-store reads a staging pass makes of it.
    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var passes: Int { lock.withLock { count } }
        func note() { lock.withLock { count += 1 } }
    }

    struct CountingBridge: EpisodeProgressSyncing {
        let bridge: EpisodeProgressLogBridge
        let reads: Reads
        func trackerEvents() async throws -> [TrackerEvent] { try await bridge.trackerEvents() }
        func episodeStates() async -> [EpisodeState] {
            reads.note()
            return await bridge.episodeStates()
        }
        func titleExtras() async -> [MediaIdentifier: TitleExtras] { await bridge.titleExtras() }
        func merge(episodes: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) async -> Bool {
            await bridge.merge(episodes: episodes, extras: extras)
        }
        func revision() async -> Int? { await bridge.revision() }
        func durableRevision() async -> Int? { await bridge.durableRevision() }
    }

    private func launch(_ home: Home, http: (any HTTPClient)? = nil, observe: Bool = true) throws -> Launch {
        let episodes = EpisodeProgressStore(path: home.marksPath, defaults: home.defaults)
        let library = try SQLiteLibraryStore(path: home.libraryPath)
        let client = LibraryLogClient(http: http ?? home.edge, baseURL: URL(string: "https://edge.example")!,
                                      keys: keys)
        let reads = Reads()
        let log = try LibraryLog(store: library,
                                 episodes: CountingBridge(bridge: EpisodeProgressLogBridge(store: episodes), reads: reads),
                                 client: client, keys: keys, device: device, statePath: home.statePath)
        let launch = Launch(episodes: episodes, library: library, log: log, reads: reads)
        if observe { home.observe(launch) }
        return launch
    }

    /// `series` series with ten episodes marked Seen each and `films` films watched, pushed and then synced quietly
    /// once, as a TV that has been in use is.
    private func home(series: Int, films: Int) async throws -> Home {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tv-relaunch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "tv-relaunch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defaults.set(device, forKey: LibraryDeviceIdentity.defaultsKey)
        let home = Home(directory: directory, defaultsName: defaultsName, defaults: defaults,
                        edge: V4Edge())
        let first = try launch(home, observe: false)
        for id in 1...series {
            let item = MediaItem(identifier: MediaIdentifier(id, .tv), title: "S\(id)", overview: "",
                                 posterPath: "/s\(id).jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
            #expect(first.episodes.markEpisodes(series: item.identifier, coords: (1...10).map { (season: 1, episode: $0) },
                                                watched: true, seriesItem: item))
        }
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        _ = try await first.library.upsertAll((1...films).map { n in
            LibraryStateMachine.markWatched(LibraryRecord(id: MediaIdentifier(n, .movie), addedAt: base,
                                                          title: "F\(n)", at: base), at: base.addingTimeInterval(1))
        })
        await first.log.sync()
        await first.log.sync()
        return home
    }

    /// The den-core calls one sync makes: a staging pass asks it about every title and season.
    private func coreCalls(_ log: LibraryLog) async -> Int {
        let tally = SyncCoreTally()
        await SyncCoreTally.$current.withValue(tally) { await log.sync() }
        return tally.byOp.values.reduce(0, +)
    }

    @Test("a relaunch with nothing changed asks den-core nothing and does not read the episode store")
    func quietRelaunch() async throws {
        try await withRetiredSQLiteFixture({ try await home(series: 40, films: 40) }) { home in
        let relaunched = try launch(home)
        let writes = home.edge.writes
        #expect(await coreCalls(relaunched.log) == 0)
        await relaunched.log.sync()
        #expect(relaunched.reads.passes == 0, "nothing moved since the last push, so the episode store is not read")
        #expect(home.edge.writes == writes)
        }
    }

    @Test("an episode marked, or a position saved, since the last push is staged and sent at the next launch")
    func episodeChangeIsStaged() async throws {
        try await withRetiredSQLiteFixture({ try await home(series: 12, films: 12) }) { home in
        _ = try await launch(home).log.sync()
        // A session that marked an episode and was closed before its push.
        let session = try launch(home)
        #expect(session.episodes.markEpisode(series: MediaIdentifier(3, .tv), season: 2, episode: 1, watched: true))
        var writes = home.edge.writes
        let relaunched = try launch(home)
        await relaunched.log.sync()
        #expect(relaunched.reads.passes > 0)
        #expect(home.edge.writes > writes, "the mark goes out")
        // A position saved while playing, with no sync scheduled for it.
        let playing = try launch(home)
        playing.episodes.record(series: MediaIdentifier(4, .tv), season: 1, episode: 3, fraction: 0.4,
                                timeSeconds: 600, syncsSoon: false)
        writes = home.edge.writes
        _ = try await launch(home).log.sync()
        #expect(home.edge.writes > writes, "the position goes out")
        }
    }

    @Test("a dismissal from Continue Watching since the last push is staged at the next launch")
    func dismissalIsStaged() async throws {
        try await withRetiredSQLiteFixture({ try await home(series: 6, films: 6) }) { home in
        _ = try await launch(home).log.sync()
        try launch(home).episodes.dismiss(MediaIdentifier(2, .tv))
        let writes = home.edge.writes
        _ = try await launch(home).log.sync()
        #expect(home.edge.writes > writes)
        }
    }

    @Test("the episode store's revision moves with each write and survives reopening")
    func tableRevision() async throws {
        let defaultsName = "tv-rev-\(UUID().uuidString)"
        try await withRetiredSQLiteFixture({
            try SQLiteTestRoot(prefix: "tv-rev") {
                UserDefaults.standard.removePersistentDomain(forName: defaultsName)
            }
        }) { fixture in
        let directory = fixture.root
        let path = directory.appendingPathComponent("episodes.sqlite").path
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        var written: Int?
        do {
            let store = EpisodeProgressStore(path: path, defaults: defaults)
            fixture.observe(store)
            let empty = try #require(await store.model.durableRevision())
            #expect(store.markEpisode(series: MediaIdentifier(9, .tv), season: 1, episode: 1, watched: true))
            written = await store.model.durableRevision()
            #expect(written != nil && written != empty)
        }
        let reopened = EpisodeProgressStore(path: path, defaults: defaults)
        fixture.observe(reopened)
        let reopenedRevision = await reopened.model.durableRevision()
        #expect(reopenedRevision == written)
        }
    }

    /// The TV's relaunch at household size (300 series with 3,000 episodes watched, 500 films), each request 50 ms
    /// away. Off unless `DEN_LATENCY_BENCH=1`.
    @Test("benchmark: TV relaunch first sync, household size, 50 ms",
          .enabled(if: ProcessInfo.processInfo.environment["DEN_LATENCY_BENCH"] == "1"))
    func relaunchBenchmark() async throws {
        try await withRetiredSQLiteFixture({ try await home(series: 300, films: 500) }, operation: { home in
        let slow = DelayedEdge(home.edge, latency: .milliseconds(50))
        var runs: [Int] = []
        var calls: [Int] = []
        for _ in 0..<5 {
            let relaunched = try launch(home, http: slow)
            let started = ContinuousClock.now
            await relaunched.log.sync()
            runs.append(Perf.since(started))
            calls.append(relaunched.reads.passes)
        }
        print("BENCH TV relaunch first sync (300 series, 3000 episodes, 500 films) @ 50 ms: "
              + "median \(runs.sorted()[runs.count / 2]) ms (runs \(runs)), episode-store passes \(calls)")
        })
    }
}

/// Holds every request `latency` before the wrapped edge answers it.
private final class DelayedEdge: HTTPClient, @unchecked Sendable {
    let wrapped: any HTTPClient
    let latency: Duration
    init(_ wrapped: any HTTPClient, latency: Duration) {
        self.wrapped = wrapped
        self.latency = latency
    }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await Task.sleep(for: latency)
        return try await wrapped.data(for: request)
    }
}
