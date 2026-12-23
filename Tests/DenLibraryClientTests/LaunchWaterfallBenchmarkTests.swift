import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// Benchmarks under injected latency run only when asked: `DEN_LATENCY_BENCH=1` (`TEST_RUNNER_DEN_LATENCY_BENCH=1`
/// through xcodebuild).
private let latencyBench = ProcessInfo.processInfo.environment["DEN_LATENCY_BENCH"] == "1"

/// Launch paths timed under the latency a slow device sees: 50 ms per request on the TV's LAN, 150 ms on a phone over
/// cellular. Every request sleeps that long before it is answered, so what a path costs is how many round trips it
/// waits on one after another.
@MainActor
@Suite("Launch waterfalls under latency", .serialized, .enabled(if: latencyBench))
struct LaunchWaterfallBenchmarkTests {
    private let key = Data(repeating: 0x42, count: 32)
    private let edgeURL = URL(string: "https://edge.test/runtime")!

    /// The phone's launch: 1,500 titles in the profile library, 25 of them incomplete the way the device's are — 20
    /// unreleased films TMDB has no rating for (their answer changes nothing) and 5 bare ids. Timed from the refresh to
    /// the last hydrated title published.
    @Test("benchmark: launch display hydration", arguments: [50, 150])
    func displayHydration(latencyMS: Int) async throws {
        let latency = Duration.milliseconds(latencyMS)
        var runs: [Int] = []
        var writes: [Int] = []
        for _ in 0..<5 {
            let (store, cleanup) = try Self.store()
            defer { cleanup() }
            _ = try await store.upsertAll(Self.household(1_500))
            let model = LibraryModel(store: store)
            model.resolveDisplay = Self.lookup(latency)
            let before = try #require(await store.revision())
            let started = ContinuousClock.now
            await model.refresh(waitForDisplay: true)
            runs.append(Perf.since(started))
            writes.append(try #require(await store.revision()) - before)
            #expect(model.watchlist.count == 1_500)
            #expect(await store.item(MediaIdentifier(1_000_001, .movie))?.posterPath == "/1000001.jpg")
        }
        print("BENCH display hydration (25 of 1500 incomplete) @ \(latencyMS) ms: median "
              + "\(runs.sorted()[runs.count / 2]) ms (runs \(runs)); store writes \(writes.sorted()[writes.count / 2])")
    }

    /// Whether the activation's log sync waits on display hydration: a relaunched log's first sync timed alone, and
    /// with the 25-title hydration started just before it.
    @Test("benchmark: first log sync after launch, with and without hydration in flight", arguments: [150])
    func syncBesideHydration(latencyMS: Int) async throws {
        let latency = Duration.milliseconds(latencyMS)
        var alone: [Int] = []
        var beside: [Int] = []
        for run in 0..<10 {
            let hydrate = run.isMultiple(of: 2)
            let (store, cleanup) = try Self.store()
            defer { cleanup() }
            _ = try await store.upsertAll(Self.household(1_500))
            let model = LibraryModel(store: store)
            let edge = LatencyHTTP(RuntimeEdge(existing: true), latency: latency)
            let logPath = FileManager.default.temporaryDirectory.appending(path: "waterfall-log-\(UUID()).sqlite").path
            defer { Self.remove(logPath) }
            let first = try sync(model, edge, logPath)
            _ = await first.sync()
            first.setActive(false)
            // A relaunch: a fresh log over the same state, whose first push stages the library once.
            let relaunched = try sync(model, edge, logPath)
            if hydrate { model.resolveDisplay = Self.lookup(latency) }
            await model.refresh()
            let started = ContinuousClock.now
            _ = await relaunched.sync()
            if hydrate { beside.append(Perf.since(started)) } else { alone.append(Perf.since(started)) }
        }
        print("BENCH first log sync @ \(latencyMS) ms: alone median \(alone.sorted()[alone.count / 2]) ms (\(alone)); "
              + "with hydration in flight \(beside.sorted()[beside.count / 2]) ms (\(beside))")
    }

    private func sync(_ model: LibraryModel, _ edge: LatencyHTTP, _ path: String) throws -> RemoteLibrarySync {
        try RemoteLibrarySync(library: model, http: edge, edgeURL: edgeURL, libraryKey: key,
                              deviceIdentity: { .init(id: "0000000000000001") }, statePath: path)
    }

    /// A TMDB detail lookup `latency` away: a bare id gains its title and poster; the rest answer what they hold,
    /// with no rating, as TMDB does for a film not yet released.
    private static func lookup(_ latency: Duration) -> @Sendable (MediaIdentifier) async -> MediaItem? {
        { id in
            try? await Task.sleep(for: latency)
            return MediaItem(identifier: id, title: "Title \(id.id.rawValue)", overview: "",
                             posterPath: "/\(id.id.rawValue).jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil)
        }
    }

    /// `count` listed films: the first five bare ids, the next twenty with a title and poster but no rating, and the
    /// rest complete.
    static func household(_ count: Int) -> [LibraryRecord] {
        (1...count).map { n in
            let bare = n <= 5
            let base = LibraryRecord(
                id: MediaIdentifier(1_000_000 + n, .movie), addedAt: Date(timeIntervalSince1970: Double(n)),
                title: bare ? "" : "Title \(1_000_000 + n)", posterPath: bare ? nil : "/\(1_000_000 + n).jpg",
                voteAverage: n <= 25 ? nil : 7, at: Date(timeIntervalSince1970: 0)
            )
            return LibraryStateMachine.addToWatchlist(base, at: Date(timeIntervalSince1970: Double(n)))
        }
    }

    private static func store() throws -> (SQLiteLibraryStore, () -> Void) {
        let path = FileManager.default.temporaryDirectory.appending(path: "waterfall-\(UUID()).sqlite").path
        return (try SQLiteLibraryStore(path: path), { remove(path) })
    }

    private static func remove(_ path: String) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
    }
}

/// Holds every request `latency` before the wrapped client answers it.
final class LatencyHTTP: HTTPClient, @unchecked Sendable {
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
