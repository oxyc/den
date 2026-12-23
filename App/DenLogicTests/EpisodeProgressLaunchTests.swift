import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// Opening the episode store at launch, at the size of a real household.
///
/// On the owner's Apple TV the open once held the main thread for 1.4 s before the first frame, while a simulator with
/// an empty household did it in milliseconds — so it is measured here on a household-sized fixture built through
/// the store's own API.
@MainActor
@Suite("Episode store at launch")
struct EpisodeProgressLaunchTests {
    /// A clock that moves one second per reading, so every stamp the fixture writes is distinct and repeatable.
    private final class Clock: @unchecked Sendable {
        var t = Date(timeIntervalSince1970: 1_750_000_000)
        func next() -> Date { t = t.addingTimeInterval(1); return t }
    }

    private struct Household {
        let defaults: UserDefaults
        let path: String
        let store: EpisodeProgressStore
        let clock: Clock
    }

    private static func series(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .tv), title: "S\(id)", overview: "",
                  posterPath: "/p\(id).jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    /// 300 series with ten episodes marked Seen each (3,000 tracker events), 120 of them part-way into season 2,
    /// 30 with an episode un-watched again, 10 dismissed from Continue Watching, and 1,500 episodes of another
    /// 150 series that arrived from another device through the record log: 4,620 rows in all.
    private static func household(peerSeries: Int = 150, in directory: URL) throws -> Household {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        defaults.set("aaaaaaaaaaaaaaaa", forKey: LibraryDeviceIdentity.defaultsKey)
        let path = directory.appendingPathComponent("episodes-\(UUID().uuidString).sqlite").path
        let clock = Clock()
        let store = EpisodeProgressStore(path: path, defaults: defaults, now: { clock.next() })
        for id in 1...300 {
            #expect(store.markEpisodes(series: MediaIdentifier(id, .tv), coords: (1...10).map { (season: 1, episode: $0) },
                                       watched: true, seriesItem: series(id)))
        }
        for id in 1...120 {
            store.record(series: MediaIdentifier(id, .tv), season: 2, episode: 1, fraction: 0.4,
                         seriesItem: series(id), timeSeconds: 900)
        }
        for id in stride(from: 1, through: 300, by: 10) {
            #expect(store.markEpisode(series: MediaIdentifier(id, .tv), season: 1, episode: 10, watched: false))
        }
        for id in stride(from: 5, through: 300, by: 30) { store.dismiss(MediaIdentifier(id, .tv)) }
        var peer: [EpisodeState] = []
        for id in 1000..<(1000 + peerSeries) {
            for episode in 1...10 {
                let stamp = WireStamp(t: Int64(1_740_000_000_000 + id * 100 + episode), c: 0, d: "peer")
                let row = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: id), season: 1, episode: episode,
                                     progress: WireProgress(value: 1, at: stamp, viewing: 0))
                peer.append(try #require(EpisodeState(row: row)))
            }
        }
        _ = store.mergeFromLog(episodes: peer, extras: [:])
        return Household(defaults: defaults, path: path, store: store, clock: clock)
    }

    /// Everything a reader of the store can observe.
    private struct Snapshot: Equatable {
        let marks: [String: EpisodeProgressStore.Mark]
        let watchedKeys: Set<String>
        let unwatched: [String: Date]
        let dismissed: [String: Date]
        let canonical: [String: EpisodeRow]
        let journal: Set<String>
        let continueWatching: [String]

        @MainActor init(_ store: EpisodeProgressStore) {
            marks = store.marks
            watchedKeys = store.watchedKeys
            unwatched = store.unwatched
            dismissed = store.dismissed
            canonical = store.canonicalEpisodes
            journal = Set(store.trackerJournal.keys)
            continueWatching = store.continueWatching().map {
                "\($0.id.id.rawValue) s\($0.coord.season)e\($0.coord.episode) \($0.fraction) \($0.updatedAt.timeIntervalSince1970)"
            }.sorted()
        }

        /// Each field that differs from `other`, by name.
        func differences(from other: Snapshot) -> [String] {
            var names: [String] = []
            if marks != other.marks {
                let keys = Set(marks.keys).union(other.marks.keys).filter { marks[$0] != other.marks[$0] }
                names.append("marks \(keys.sorted().prefix(3))")
            }
            if watchedKeys != other.watchedKeys { names.append("watchedKeys") }
            if unwatched != other.unwatched { names.append("unwatched") }
            if dismissed != other.dismissed { names.append("dismissed") }
            if canonical != other.canonical { names.append("canonical") }
            if journal != other.journal { names.append("journal") }
            if continueWatching != other.continueWatching {
                let only = Set(continueWatching).symmetricDifference(other.continueWatching).sorted().prefix(4)
                names.append("continueWatching \(only)")
            }
            return names
        }
    }

    @Test("reopening a household-sized store shows exactly what the running store showed, asking den-core nothing")
    func reopenIsUnchanged() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "episode-reopen") }, operation: { fixture in
        let home = try Self.household(in: fixture.root)
        fixture.observe(home.store)
        #expect(home.store.canonicalEpisodes.count == 4_620)
        // 3,000 Seen and 30 un-watched; the 120 part-way plays are no tracker intent and journal nothing.
        #expect(home.store.trackerJournal.count == 3_030)
        let running = Snapshot(home.store)
        // Every one of the 300 series but the 10 dismissed: each keeps its marks (no cap demotes them to bare flags),
        // and a series with no layout yet stays on the row (`pending_layout`), as on the iPhone.
        #expect(running.continueWatching.count == 290, "\(running.continueWatching.count) on the row")
        let tally = SyncCoreTally()
        let reopened = SyncCoreTally.$current.withValue(tally) {
            EpisodeProgressStore(path: home.path, defaults: home.defaults, now: { home.clock.next() })
        }
        fixture.observe(reopened)
        #expect(tally.byOp["episode_mark", default: 0] == 0, "an open reads rows; it replays nothing: \(tally.byOp)")
        #expect(Snapshot(reopened).differences(from: running).isEmpty, "\(Snapshot(reopened).differences(from: running))")
        })
    }

    @Test("the launch path opens the same store off the main thread")
    func offMainOpenIsUnchanged() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "episode-off-main") }, operation: { fixture in
        let home = try Self.household(in: fixture.root)
        fixture.observe(home.store)
        let path = home.path
        let store = EpisodeProgressStore(opening: { path }, defaults: home.defaults, now: { home.clock.next() })
        fixture.observe(store)
        #expect(!store.isLoaded)
        await store.ready()
        #expect(store.isLoaded)
        #expect(Snapshot(store).differences(from: Snapshot(home.store)).isEmpty,
                "\(Snapshot(store).differences(from: Snapshot(home.store)))")
        })
    }

    /// The case the off-main open must never get wrong: something read before the saved state is open. It must
    /// wait for the real answer, not report the empty placeholder — an episode watched yesterday shown unwatched.
    @Test("a read before the off-main open finishes waits for it instead of answering unwatched")
    func readBeforeOpenWaits() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "episode-read-wait") }, operation: { fixture in
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let path = fixture.root.appendingPathComponent("episodes.sqlite").path
        let id = MediaIdentifier(101, .tv)
        let seed = EpisodeProgressStore(path: path, defaults: defaults)
        fixture.observe(seed)
        #expect(seed.markEpisode(series: id, season: 1, episode: 1, watched: true))
        let release = DispatchSemaphore(value: 0)
        let store = EpisodeProgressStore(opening: { release.wait(); return path }, defaults: defaults)
        fixture.observe(store)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) { release.signal() }
        #expect(!store.isLoaded)
        #expect(store.isWatched(series: id, season: 1, episode: 1))
        #expect(store.isLoaded)
        #expect(!store.isWatched(series: id, season: 1, episode: 2))
        })
    }

    @Test("launch cost of a household-sized store")
    func launchBenchmark() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "episode-launch-cost") }, operation: { fixture in
        let home = try Self.household(in: fixture.root)
        fixture.observe(home.store)
        let clock = ContinuousClock()
        var onMain: [Int] = []
        for _ in 0..<3 {
            onMain.append(Perf.milliseconds(clock.measure {
                let store = EpisodeProgressStore(path: home.path, defaults: home.defaults, now: { home.clock.next() })
                fixture.observe(store)
            }))
        }
        let path = home.path
        let started = ContinuousClock.now
        var store: EpisodeProgressStore?
        let handOff = Perf.milliseconds(clock.measure {
            store = EpisodeProgressStore(opening: { path }, defaults: home.defaults, now: { home.clock.next() })
        })
        await store?.ready()
        if let store { fixture.observe(store) }
        print("BENCH episode store open on the calling thread: \(onMain) ms; launch path: \(handOff) ms on the main "
              + "thread, open after \(Perf.since(started)) ms off it (rows \(home.store.canonicalEpisodes.count), "
              + "journal \(home.store.trackerJournal.count), marks \(home.store.marks.count))")
        })
    }

    /// One episode marked Seen in a household of ~7,000 watched episodes: what reaches the disk, and how long it
    /// takes. The bytes are the write-ahead log's growth from empty, so they count every page SQLite wrote.
    @Test("one episode mark at household size writes a few rows in one commit, not every watched episode")
    func singleMarkCost() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "episode-mark-cost") }, operation: { fixture in
        let home = try Self.household(peerSeries: 450, in: fixture.root)
        fixture.observe(home.store)
        let table = try KeyValueTable(path: home.path, table: EpisodeLibraryModel.tableName, tracksRevision: true)
        fixture.observe(table)
        let watched = home.store.marks.values.filter { $0.fraction >= LibraryRecord.watchedThreshold }.count
        let clock = ContinuousClock()
        var bytes: [Int] = []
        var commits: [Int] = []
        var onMain: [Double] = []
        for id in 1...9 {
            try table.truncateLog()
            let main = clock.measure {
                #expect(home.store.markEpisode(series: MediaIdentifier(id, .tv), season: 3, episode: 1, watched: true))
            }
            _ = table.all()   // waits for anything still queued, so the log holds the whole mark
            bytes.append(try FileManager.default.attributesOfItem(atPath: home.path + "-wal")[.size] as? Int ?? 0)
            commits.append(try Self.commits(inLog: home.path + "-wal"))
            onMain.append(Double(main.components.seconds) * 1_000 + Double(main.components.attoseconds) / 1e15)
        }
        print("BENCH single episode mark (\(watched) watched episodes): WAL bytes \(bytes.sorted()[bytes.count / 2]) "
              + "(all \(bytes)); commits \(commits.sorted()[commits.count / 2]) (all \(commits)); main thread "
              + "\(String(format: "%.2f", onMain.sorted()[onMain.count / 2])) ms")
        #expect(watched > 6_000)
        #expect(bytes.sorted()[bytes.count / 2] < 150_000)
        #expect(commits.allSatisfy { $0 == 1 }, "the row, its tracker event and display commit together: \(commits)")
        })
    }

    /// The commits in a SQLite write-ahead log: frames of the log's current salt whose header names the database size
    /// after a commit (zero on every other frame).
    private static func commits(inLog path: String) throws -> Int {
        let log = try Data(contentsOf: URL(fileURLWithPath: path))
        guard log.count >= 32 else { return 0 }
        func word(_ offset: Int) -> UInt32 {
            log[log.startIndex + offset..<log.startIndex + offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        let pageSize = Int(word(8))
        let salt = (word(16), word(20))
        var count = 0
        var frame = 32
        while frame + 24 + pageSize <= log.count, (word(frame + 8), word(frame + 12)) == salt {
            if word(frame + 4) != 0 { count += 1 }
            frame += 24 + pageSize
        }
        return count
    }
}
