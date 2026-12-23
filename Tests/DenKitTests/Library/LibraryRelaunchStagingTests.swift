import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

/// The first push after a launch. It staged the whole library on every launch, because what said "nothing changed
/// since the last push" lived only in the process: on the owner's phone that was the activation's 2–3.5 s. A relaunched
/// log now trusts a quiet staging it recorded, and only while nothing it covers has moved since.
@Suite("Library log relaunch staging", .serialized)
struct LibraryRelaunchStagingTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
    private let device = "aaaaaaaaaaaaaaaa"
    private static let episodesPerSeries = 16

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_789_000_000 + seconds) }

    /// An episode store whose revision survives relaunch, as the phone's does: a counter kept beside the states.
    actor Episodes: EpisodeProgressSyncing {
        private(set) var states: [EpisodeState]
        private var written: Int
        private let durable: Bool
        init(states: [EpisodeState], durable: Bool = true) {
            self.states = states
            self.durable = durable
            written = Int.random(in: 1...(1 << 40))
        }
        func episodeStates() async -> [EpisodeState] { states }
        func titleExtras() async -> [MediaIdentifier: TitleExtras] { [:] }
        func merge(episodes: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) async -> Bool { false }
        func revision() async -> Int? { written }
        func durableRevision() async -> Int? { durable ? written : nil }
        func edit(_ index: Int, _ change: (inout EpisodeState) -> Void) {
            change(&states[index])
            written += 1
        }
    }

    struct Home {
        let directory: URL
        let store: SQLiteLibraryStore
        let episodes: Episodes
        let edge: FakeLibraryEdge
        var statePath: String { directory.appendingPathComponent("state.sqlite").path }
    }

    /// `series` series on the watchlist with every episode watched, and `films` films watched, already pushed once.
    private func home(series: Int, films: Int, durableEpisodes: Bool = true) async throws -> Home {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("relaunch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try SQLiteLibraryStore(path: directory.appendingPathComponent("library.sqlite").path)
        var records: [LibraryRecord] = []
        for n in 0..<series {
            records.append(LibraryStateMachine.addToWatchlist(
                LibraryRecord(id: MediaIdentifier(5000 + n, .tv), addedAt: at(0), title: "Series \(n)", at: at(0)),
                at: at(Double(n))))
        }
        for n in 0..<films {
            let base = LibraryRecord(id: MediaIdentifier(1000 + n, .movie), addedAt: at(0), title: "Film \(n)", at: at(0))
            records.append(LibraryStateMachine.markWatched(base, at: at(Double(10_000 + n))))
        }
        _ = try await store.upsertAll(records)
        var states: [EpisodeState] = []
        for n in 0..<(series * Self.episodesPerSeries) {
            let episode = n % Self.episodesPerSeries
            var row = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 5000 + n / Self.episodesPerSeries),
                                 season: 1 + episode / 8, episode: 1 + episode % 8,
                                 progress: WireProgress(value: 0, at: .zero, viewing: 0))
            row.progress = WireProgress(value: 1, at: WireStamp(t: Int64(1_789_100_000_000 + n * 1000), c: 0, d: device),
                                        viewing: 0)
            states.append(try #require(EpisodeState(row: row)))
        }
        let home = Home(directory: directory, store: store, episodes: Episodes(states: states, durable: durableEpisodes),
                        edge: FakeLibraryEdge(missing: true))
        _ = try await log(home).sync()
        return home
    }

    /// A launch: a log opened afresh over the same saved state, the same stores and the same den-edge.
    private func log(_ home: Home, http: (any HTTPClient)? = nil, device: String? = nil,
                     statePath: String? = nil) throws -> LibraryLog {
        let client = LibraryLogClient(http: http ?? home.edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: home.store, episodes: home.episodes, client: client, keys: keys,
                              device: device ?? self.device, statePath: statePath ?? home.statePath)
    }

    @Test("a relaunch with nothing changed stages nothing; a quiet sync after it stages nothing either")
    func quietRelaunch() async throws {
        let home = try await home(series: 12, films: 12)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()   // the first quiet staging, which records itself
        let relaunched = try log(home)
        let writes = home.edge.state.withLock(\.writes)
        _ = await relaunched.sync()
        #expect(await relaunched.libraryPasses == 0, "nothing moved since the last push, so nothing is read")
        _ = await relaunched.sync()
        #expect(await relaunched.libraryPasses == 0)
        #expect(home.edge.state.withLock(\.writes) == writes)
    }

    @Test("a library write made after the last push — an edit, or one a crash cut off before its push — is staged")
    func storeWriteAfterLastPush() async throws {
        let home = try await home(series: 12, films: 12)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()
        let film = MediaIdentifier(1000, .movie)
        let watched = try #require(await home.store.item(film))
        try await home.store.upsert(LibraryStateMachine.unwatch(watched, at: at(50_000)))
        let writes = home.edge.state.withLock(\.writes)
        let relaunched = try log(home)
        _ = await relaunched.sync()
        #expect(await relaunched.libraryPasses == 1)
        #expect(home.edge.state.withLock(\.writes) == writes + 1, "the unwatched film goes out")
    }

    @Test("an episode edit made after the last push is staged")
    func episodeEditAfterLastPush() async throws {
        let home = try await home(series: 12, films: 12)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()
        await home.episodes.edit(0) { state in
            state.progress = 0.5
            state.progressAt = at(200_000)
            state.wireRow = nil
        }
        let writes = home.edge.state.withLock(\.writes)
        let relaunched = try log(home)
        _ = await relaunched.sync()
        #expect(await relaunched.libraryPasses == 1)
        #expect(home.edge.state.withLock(\.writes) == writes + 1, "the edited season goes out")
    }

    @Test("another device's write pulled in after the last quiet staging is staged against")
    func pulledChange() async throws {
        let home = try await home(series: 12, films: 12)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()
        // Another phone of the same library, with its own store and state, unwatches a film.
        let other = Home(directory: home.directory, store: try SQLiteLibraryStore(path: ":memory:"),
                         episodes: Episodes(states: []), edge: home.edge)
        let otherLog = try log(other, device: "bbbbbbbbbbbbbbbb",
                               statePath: home.directory.appendingPathComponent("other.sqlite").path)
        _ = await otherLog.sync()
        let film = MediaIdentifier(1000, .movie)
        let watched = try #require(await other.store.item(film))
        try await other.store.upsert(LibraryStateMachine.unwatch(watched, at: at(60_000)))
        _ = await otherLog.sync()

        let relaunched = try log(home)
        _ = await relaunched.sync()
        #expect(await home.store.item(film)?.status.value != .watched, "the pull took the other phone's unwatch")
        #expect(await relaunched.libraryPasses == 1, "the pull moved the library, so the push stages it")
    }

    /// Another device's settings — its heartbeat in `devices`, a preference — arrive on nearly every pull. Staging
    /// reads none of them, so they leave the saved quiet staging standing.
    @Test("another device's settings pulled in since the last quiet staging do not make the relaunch stage")
    func pulledSettings() async throws {
        let home = try await home(series: 12, films: 12)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()
        let other = Home(directory: home.directory, store: try SQLiteLibraryStore(path: ":memory:"),
                         episodes: Episodes(states: []), edge: home.edge)
        let client = LibraryLogClient(http: home.edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let otherLog = try LibraryLog(store: other.store, episodes: other.episodes, settings: Preferences(), client: client,
                                      keys: keys, device: "bbbbbbbbbbbbbbbb",
                                      statePath: home.directory.appendingPathComponent("other.sqlite").path)
        _ = await otherLog.sync()
        let writes = home.edge.state.withLock(\.writes)
        _ = await otherLog.sync()
        #expect(home.edge.state.withLock(\.writes) == writes, "the other device's settings are already written")

        let relaunched = try log(home)
        _ = await relaunched.sync()
        #expect(await relaunched.libraryPasses == 0)
    }

    @Test("an episode store that cannot promise its revision across launches is staged at every launch")
    func undurableEpisodes() async throws {
        let home = try await home(series: 4, films: 4, durableEpisodes: false)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()
        let relaunched = try log(home)
        _ = await relaunched.sync()
        #expect(await relaunched.libraryPasses == 1)
    }

    @Test("a library store file made again from nothing is staged, whatever its revision says")
    func replacedStore() async throws {
        let home = try await home(series: 4, films: 4)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()
        let fresh = try SQLiteLibraryStore(path: home.directory.appendingPathComponent("library-2.sqlite").path)
        _ = try await fresh.upsertAll(await home.store.allIncludingTombstones())
        let replaced = Home(directory: home.directory, store: fresh, episodes: home.episodes, edge: home.edge)
        let relaunched = try log(replaced)
        _ = await relaunched.sync()
        #expect(await relaunched.libraryPasses == 1)
    }

    /// The phone's activation: a household-sized library (500 series with 8,000 episodes watched, 500 films), its first
    /// sync after a relaunch, each request `latency` away. Off unless `DEN_LATENCY_BENCH=1`.
    @Test("benchmark: first sync after a relaunch, household size", .enabled(if: latencyBench),
          arguments: [50, 150])
    func relaunchUnderLatency(latencyMS: Int) async throws {
        let home = try await home(series: 500, films: 500)
        defer { try? FileManager.default.removeItem(at: home.directory) }
        _ = try await log(home).sync()
        let slow = LatencyEdge(home.edge, latency: .milliseconds(latencyMS))
        var runs: [Int] = []
        var passes: [Int] = []
        for _ in 0..<5 {
            let relaunched = try log(home, http: slow)
            let started = ContinuousClock.now
            _ = await relaunched.sync()
            runs.append(Perf.since(started))
            passes.append(await relaunched.libraryPasses)
        }
        print("BENCH relaunch first sync (500 series, 8000 episodes, 500 films) @ \(latencyMS) ms: median "
              + "\(runs.sorted()[runs.count / 2]) ms (runs \(runs)), whole-library passes \(passes)")
    }
}

/// One device's preferences, as the settings bridge hands them to the log.
private actor Preferences: SettingsSyncing {
    func settings() -> [String: [String: ConfigValue?]] { ["prefs": ["den.hideAnime": .bool(true)]] }
    func apply(_ changes: [String: [String: ConfigValue?]]) {}
}

/// Benchmarks under injected latency run only when asked: `DEN_LATENCY_BENCH=1`.
private let latencyBench = ProcessInfo.processInfo.environment["DEN_LATENCY_BENCH"] == "1"

/// Holds every request `latency` before the wrapped edge answers it.
private final class LatencyEdge: HTTPClient, @unchecked Sendable {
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
