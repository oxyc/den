// swiftlint:disable file_length
import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DenKit

/// What one library sync costs on a library the size of the owner's TV: 500 series with 8,000 episodes watched, 500
/// films each carrying a journalled action, and a connected tracker whose outbox already holds the receipts of
/// everything reconciliation implies. A sync with nothing new must not re-derive any of that; a sync after one edit
/// must re-derive only that title, and arrive where a log deriving everything afresh would.
@Suite("Library sync cost at real size", .serialized)
struct LibrarySyncCostTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
    private let device = "aaaaaaaaaaaaaaaa"
    private static let episodesPerSeries = 16
    /// Full 500/500 (and 600/100) household-size fixtures run under `DEN_BENCH=1`; ordinary test runs use 50/50 so
    /// every structural invariant and code path runs in seconds.
    private static var bench: Bool { ProcessInfo.processInfo.environment["DEN_BENCH"] == "1" }

    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_789_000_000 + seconds) }

    /// A connected SIMKL that takes every write, counting how often its credential is read.
    final class Tracker: WatchTracker, @unchecked Sendable {
        let id = TrackerID.simkl
        let credentialReads = Mutex(0)
        var isConnected: Bool { true }
        var deliveryIdentity: String? {
            credentialReads.withLock { $0 += 1 }
            return "account-fingerprint"
        }
        var libraryAccountID: String? { "42" }
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            TrackerJournalSnapshot(watched: [], watchlist: [], ratings: [], episodesComplete: true)
        }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
    }

    /// The TV's episode store: every episode's state, and the journal of the episode marks made on it.
    actor Episodes: EpisodeProgressSyncing {
        private(set) var states: [EpisodeState]
        let events: [TrackerEvent]
        private var written = 0
        init(states: [EpisodeState], events: [TrackerEvent]) {
            self.states = states
            self.events = events
        }
        func trackerEvents() async throws -> [TrackerEvent] { events }
        func episodeStates() async -> [EpisodeState] { states }
        func titleExtras() async -> [MediaIdentifier: TitleExtras] { [:] }
        func merge(episodes: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) async -> Bool { false }
        func revision() async -> Int? { written }
        /// Starts at 0 with every instance, so it promises nothing across launches.
        func durableRevision() async -> Int? { nil }
        /// One local edit, as the player or a Seen press makes it.
        func edit(_ index: Int, _ change: (inout EpisodeState) -> Void) {
            change(&states[index])
            written += 1
        }
    }

    /// What the tracker feed and the outbox report back.
    final class Taps: Sendable {
        let persists = Mutex(0)
        let handed = Mutex<[PendingPush]>([])
        let outbox = Mutex<PushOutbox?>(nil)
    }

    struct World {
        let directory: URL
        let store: SQLiteLibraryStore
        let episodes: Episodes
        let edge: FakeLibraryEdge
        let tracker: Tracker
        let log: LibraryLog
        let outboxStore: TrackerOutboxStore
        let taps: Taps
    }

    /// Process CPU time, user and system, in seconds.
    private static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// The library's records: series on the watchlist, and films marked watched, each with its journalled event.
    private func library(series: Int, films: Int, at path: String) async throws -> SQLiteLibraryStore {
        let store = try SQLiteLibraryStore(path: path)
        for n in 0..<series {
            let record = LibraryStateMachine.addToWatchlist(
                LibraryRecord(id: MediaIdentifier(5000 + n, .tv), addedAt: at(0), title: "Series \(n)", at: at(0)),
                at: at(Double(n)))
            try await store.upsert(record)
        }
        for n in 0..<films {
            let base = LibraryRecord(id: MediaIdentifier(1000 + n, .movie), addedAt: at(0), title: "Film \(n)", at: at(0))
            let before = TitleRow(record: base, device: device, known: nil)
            let watched = LibraryStateMachine.markWatched(base, at: at(Double(10_000 + n)))
            let after = TitleRow(record: watched, device: device, known: before)
            let event = try #require(try TrackerEvent.capture(before: .title(before), after: .title(after),
                                                             at: after.newestStamp, id: "film-\(n)"))
            try await store.commit(watched, events: [event])
        }
        return store
    }

    /// Every episode of every series watched, with one mark in thirteen journalled.
    private func episodes(series: Int) throws -> Episodes {
        var states: [EpisodeState] = []
        var events: [TrackerEvent] = []
        for n in 0..<(series * Self.episodesPerSeries) {
            let title = WireTitle(type: .tv, id: 5000 + n / Self.episodesPerSeries)
            let episode = n % Self.episodesPerSeries
            let unseen = EpisodeRow(schema: 2, title: title, season: 1 + episode / 8, episode: 1 + episode % 8,
                                    progress: WireProgress(value: 0, at: .zero, viewing: 0))
            var seen = unseen
            seen.progress = WireProgress(value: 1, at: WireStamp(t: Int64(1_789_100_000_000 + n * 1000), c: 0, d: device),
                                         viewing: 0)
            states.append(try #require(EpisodeState(row: seen)))
            if n.isMultiple(of: 13) {
                events.append(try #require(try TrackerEvent.capture(before: .episode(unseen), after: .episode(seen),
                                                                    at: seen.progress.at, id: "ep-\(n)")))
            }
        }
        return Episodes(states: states, events: events)
    }

    /// The same episode store, reporting no revision.
    struct Unversioned: EpisodeProgressSyncing {
        let episodes: Episodes
        func trackerEvents() async throws -> [TrackerEvent] { try await episodes.trackerEvents() }
        func episodeStates() async -> [EpisodeState] { await episodes.episodeStates() }
        func titleExtras() async -> [MediaIdentifier: TitleExtras] { await episodes.titleExtras() }
        func merge(episodes states: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) async -> Bool {
            await episodes.merge(episodes: states, extras: extras)
        }
        func revision() async -> Int? { nil }
        func durableRevision() async -> Int? { nil }
    }

    private func log(in directory: URL, store: SQLiteLibraryStore, episodes: Episodes, edge: FakeLibraryEdge,
                     taps: Taps, revisions: Bool = true) throws -> LibraryLog {
        var feed = LibraryLog.TrackerFeed(since: at(0), send: { _ in })
        feed.reconcileEvents = { pushes in
            taps.handed.withLock { $0 = pushes }
            await taps.outbox.withLock { $0 }?.reconcileEvents(pushes)
        }
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let source: any EpisodeProgressSyncing = revisions ? episodes : Unversioned(episodes: episodes)
        return try LibraryLog(store: store, episodes: source, client: client, keys: keys, device: device,
                              statePath: directory.appendingPathComponent("state.sqlite").path, trackerFeed: feed)
    }

    private func world(series: Int, films: Int) async throws -> World {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-cost-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try await library(series: series, films: films,
                                      at: directory.appendingPathComponent("library.sqlite").path)
        let episodes = try episodes(series: series)
        let edge = FakeLibraryEdge(missing: true)
        let taps = Taps()
        let log = try log(in: directory, store: store, episodes: episodes, edge: edge, taps: taps)
        // The first sync writes the whole library to den-edge and reconciles it: what the outbox has long since
        // delivered on a TV that has been in use.
        _ = await log.sync()
        #expect(edge.state.withLock(\.writes) == series * (1 + Self.episodesPerSeries / 8) + films,
                "every series, its two seasons, and every film")
        let implied = taps.handed.withLock { $0 }
        #expect(implied.count > series * Self.episodesPerSeries / 2, "\(implied.count)")
        var rows: [PendingPush] = []
        for (index, push) in implied.enumerated() {
            var row = push
            row.accounts = [TrackerID.simkl.rawValue: "account-fingerprint"]
            if index < implied.count - 20 {
                row.completed = true
                row.deliveredTo = [TrackerID.simkl.rawValue]
            } else {
                row.retryAfter = Date().addingTimeInterval(86_400)   // a small backlog waiting out a backoff
                row.attempts = 3
            }
            rows.append(row)
        }
        let outboxStore = try TrackerOutboxStore(path: directory.appendingPathComponent("outbox.sqlite").path)
        try outboxStore.save(rows)
        let tracker = Tracker()
        let outbox = PushOutbox(sync: WatchSync([tracker]), load: { (try? outboxStore.load()) ?? [] },
                                requireJournal: true,
                                durablePersist: { pushes in
                                    taps.persists.withLock { $0 += 1 }
                                    try outboxStore.save(pushes)
                                },
                                sleep: RecordingSleeper().sleep)   // the 1 s pacing between batches is not the cost measured
        taps.outbox.withLock { $0 = outbox }
        // One sync with the outbox behind it, as the TV's first after launch.
        _ = await log.sync()
        return World(directory: directory, store: store, episodes: episodes, edge: edge, tracker: tracker, log: log,
                     outboxStore: outboxStore, taps: taps)
    }

    struct Cost: CustomStringConvertible {
        var cpu: Double
        var wall: Duration
        var core: [String: Int]
        var persists: Int
        var credentialReads: Int
        var writes: Int
        var stagesDerived: Int
        var rowsFolded: Int
        var rowsDecoded: Int
        var libraryPasses: Int
        var description: String {
            "cpu \(String(format: "%.3f", cpu)) s, wall \(wall), den-core \(core), outbox saves \(persists), "
                + "credential reads \(credentialReads), rows written \(writes), documents staged afresh "
                + "\(stagesDerived), rows folded \(rowsFolded), rows decoded \(rowsDecoded), "
                + "whole-library passes \(libraryPasses)"
        }
    }

    private func measure(_ world: World) async -> Cost {
        let tally = SyncCoreTally()
        let persists = world.taps.persists.withLock { $0 }
        let reads = world.tracker.credentialReads.withLock { $0 }
        let writes = world.edge.state.withLock(\.writes)
        let staged = await world.log.stagesDerived
        let folded = await world.log.rowsFolded
        let decoded = await world.log.rowsDecoded
        let passes = await world.log.libraryPasses
        let cpu = Self.cpu()
        let clock = ContinuousClock()
        let start = clock.now
        await SyncCoreTally.$current.withValue(tally) { _ = await world.log.sync() }
        let elapsed = clock.now - start
        let used = Self.cpu() - cpu
        return Cost(cpu: used, wall: elapsed, core: tally.byOp,
                    persists: world.taps.persists.withLock { $0 } - persists,
                    credentialReads: world.tracker.credentialReads.withLock { $0 } - reads,
                    writes: world.edge.state.withLock(\.writes) - writes,
                    stagesDerived: await world.log.stagesDerived - staged,
                    rowsFolded: await world.log.rowsFolded - folded,
                    rowsDecoded: await world.log.rowsDecoded - decoded,
                    libraryPasses: await world.log.libraryPasses - passes)
    }

    /// One action on one film, journalled as the TV journals it: un-watched.
    private func unwatchFilm(_ world: World) async throws {
        let film = MediaIdentifier(1000, .movie)
        let watched = try #require(await world.store.item(film))
        let unwatched = LibraryStateMachine.unwatch(watched, at: at(50_000))
        let before = TitleRow(record: watched, device: device, known: nil)
        let after = TitleRow(record: unwatched, device: device, known: before)
        let undo = try #require(try TrackerEvent.capture(before: .title(before), after: .title(after),
                                                        at: after.status.at, id: "film-0-undo"))
        try await world.store.commit(unwatched, events: [undo])
    }

    /// What a reconcile handed the outbox, without the time each push was queued at.
    private func handed(_ taps: Taps) -> Set<String> {
        Set(taps.handed.withLock { $0 }.map {
            "\($0.eventID ?? "-") \($0.kind) \($0.id) \($0.season ?? -1) \($0.episode ?? -1) \($0.added) "
                + "\($0.rating ?? -1) \($0.at.timeIntervalSince1970) \($0.baseline ?? false)"
        })
    }

    @Test("a quiet sync re-derives nothing and a one-title sync only that title, at the size of a real library")
    func test_costAtRealSize() async throws {
        let world = try await world(series: Self.bench ? 500 : 50, films: Self.bench ? 500 : 50)
        defer { try? FileManager.default.removeItem(at: world.directory) }

        let loadStart = Self.cpu()
        let loaded = try world.outboxStore.load()
        print("perf-bench: outbox load \(loaded.count) rows, cpu \(String(format: "%.3f", Self.cpu() - loadStart)) s")

        let outbox = try #require(world.taps.outbox.withLock { $0 })
        let walked = await outbox.reconcilesApplied
        let quiet = await measure(world)
        print("perf-bench: no-change sync: \(quiet)")
        #expect(await outbox.reconcilesApplied == walked, "the outbox is handed what it already holds and walks none of it")
        #expect(quiet.core.isEmpty, "\(quiet)")
        #expect(quiet.persists == 0 && quiet.writes == 0, "\(quiet)")
        #expect(quiet.stagesDerived == 0 && quiet.rowsFolded == 0, "\(quiet)")
        #expect(quiet.rowsDecoded == 0, "the remembered rows are not read again: \(quiet)")
        #expect(quiet.credentialReads <= 2, "not one Keychain read per command: \(quiet)")
        // Neither staging nor the tracker reconcile reads the library, the episode store or the remembered rows.
        #expect(quiet.libraryPasses == 0, "nothing moved, so nothing is read: \(quiet)")

        try await unwatchFilm(world)
        let one = await measure(world)
        print("perf-bench: one-title sync: \(one)")
        #expect(one.writes == 1, "only the edited film is written: \(one)")
        #expect(one.stagesDerived == 1, "only the edited film is staged: \(one)")
        #expect(one.rowsFolded <= 2, "only the edited film's rows are folded: \(one)")
        #expect(one.credentialReads <= 6, "\(one)")
        #expect(world.taps.handed.withLock { $0 }.contains { $0.eventID == "film-0-undo:status" })

        let settled = await measure(world)
        print("perf-bench: no-change sync after it: \(settled)")
        #expect(settled.writes == 0 && settled.core.isEmpty, "\(settled)")
        #expect(one.libraryPasses == 2, "the edit moves the library store: one staging, one reconcile: \(one)")
        // The film's own document, now as den-edge holds it, is all that is staged again.
        #expect(settled.stagesDerived <= 1 && settled.rowsFolded <= 1, "\(settled)")
    }

    /// An edit in the episode store moves its revision, so the next sync reads the library again and writes the
    /// edited season; a store that reports no revision is read on every sync.
    @Test("an episode edit is written by the next sync; a store without a revision is always read")
    func test_episodeEditMovesTheRevision() async throws {
        let world = try await world(series: 12, films: 4)
        defer { try? FileManager.default.removeItem(at: world.directory) }
        let quiet = await measure(world)
        #expect(quiet.libraryPasses == 0 && quiet.writes == 0, "\(quiet)")
        await world.episodes.edit(0) { state in
            state.progress = 0.5
            state.progressAt = at(200_000)
            state.wireRow = nil
        }
        let edited = await measure(world)
        #expect(edited.writes == 1, "the edited season is written: \(edited)")
        #expect(edited.libraryPasses == 2, "\(edited)")

        let unversioned = try log(in: world.directory, store: world.store, episodes: world.episodes,
                                  edge: world.edge, taps: Taps(), revisions: false)
        _ = await unversioned.sync()
        let passes = await unversioned.libraryPasses
        _ = await unversioned.sync()
        #expect(await unversioned.libraryPasses == passes + 2, "no revision: staging and the reconcile read again")
    }

    /// What `body` returned, the CPU it took, and what it asked den-core.
    struct Timed<T> {
        let value: T
        let cpu: Double
        let core: [String: Int]
    }

    private func timed<T>(_ body: () async throws -> T) async rethrows -> Timed<T> {
        let tally = SyncCoreTally()
        let start = Self.cpu()
        let value = try await SyncCoreTally.$current.withValue(tally) { try await body() }
        return Timed(value: value, cpu: Self.cpu() - start, core: tally.byOp)
    }

    /// SIMKL account 42 connected on the library, so a delivery pass and the held removals read every document.
    private func connectDelivery(_ log: LibraryLog) async throws {
        let stamp = WireStamp(t: 1_800_000_000_000, c: 0, d: device)
        let since = String(decoding: try JSONEncoder().encode(stamp), as: UTF8.self)
        #expect(try await log.writeV3Exact(.settings(SettingsRow(schema: 2, name: "trackers", values: [
            "simkl:42": WireStamped(.string(#"{"access_token":"token"}"#), at: stamp),
        ])), basedOn: 0))
        #expect(try await log.writeV3Exact(.settings(SettingsRow(schema: 2, name: "deliver:simkl:42", values: [
            "since": WireStamped(.string(since), at: stamp),
            "lease": WireStamped(.stringArray([device, "2"]), at: stamp),
        ])), basedOn: 0))
    }

    private static func seconds(_ cpu: Double) -> String { String(format: "%.3f s", cpu) }

    /// What the household sync does after the log's own sync, on a library the size of the owner's TV: open the log
    /// at launch, restore the remote plays from it, and read every document for the delivery pass and the held
    /// removals. The fixture's tracker holds no receipts, so each pass sends its 100 commands and writes receipts:
    /// the worst case for delivery, not the quiet one.
    @Test("opening the log at launch, its remote plays, and the delivery reads, at the size of a real library")
    func test_launchAndDeliveryAtRealSize() async throws {
        let world = try await world(series: Self.bench ? 500 : 50, films: Self.bench ? 500 : 50)
        defer { try? FileManager.default.removeItem(at: world.directory) }
        try await connectDelivery(world.log)
        let first = await timed {
            await world.log.deliverV4(provider: "simkl", account: "42", tracker: world.tracker, device: device,
                                      now: at(2_000_000))
        }
        print("perf-bench: delivery pass: cpu \(Self.seconds(first.cpu)), den-core \(first.core)")
        #expect(first.value)

        let opened = try await timed {
            try log(in: world.directory, store: world.store, episodes: world.episodes, edge: world.edge, taps: Taps())
        }
        let rows = await opened.value.known.count
        print("perf-bench: open the log: cpu \(Self.seconds(opened.cpu)), \(rows) rows")
        #expect(await opened.value.rowsDecoded == rows, "each remembered row decoded once")
        let plays = await timed { await opened.value.remotePlaySnapshot() }
        print("perf-bench: first remote plays: cpu \(Self.seconds(plays.cpu)), den-core \(plays.core)")
        #expect(plays.core.isEmpty, "no episode in the fixture is part-way through, so no season is projected")

        // Settings shows the held removals right after the pass, at the same time. The pass wrote receipts, so the
        // documents changed: one read of the documents den-core holds, and when that answer may next change.
        let held = await timed { await world.log.heldRemovals(provider: "simkl", account: "42", now: at(2_000_000)) }
        print("perf-bench: held removals after the pass: cpu \(Self.seconds(held.cpu)), den-core \(held.core)")
        #expect(held.core == Self.pendingQuery)
        let again = await timed { await world.log.heldRemovals(provider: "simkl", account: "42", now: at(2_000_000)) }
        print("perf-bench: held removals, nothing changed: cpu \(Self.seconds(again.cpu)), den-core \(again.core)")
        #expect(again.core.isEmpty, "the same documents at the same time are not asked about again")
        #expect(again.value == held.value)
        let later = await timed { await world.log.heldRemovals(provider: "simkl", account: "42", now: at(2_000_060)) }
        print("perf-bench: held removals a minute on: cpu \(Self.seconds(later.cpu)), den-core \(later.core)")
        #expect(later.core.isEmpty, "a quiet minute does not reread every document")
        #expect(later.value == held.value)
    }

    /// A log opened afresh on the same state derives everything, as the code before this did on every sync. After
    /// an incremental sync it must find nothing left to write and hand the outbox the same commands.
    @Test("an incremental sync arrives where a log deriving everything afresh does")
    func test_incrementalMatchesAFullPass() async throws {
        let world = try await world(series: 12, films: 12)
        defer { try? FileManager.default.removeItem(at: world.directory) }
        try await unwatchFilm(world)
        _ = await world.log.sync()
        let incremental = handed(world.taps)
        let writes = world.edge.state.withLock(\.writes)

        let fresh = Taps()
        let full = try log(in: world.directory, store: world.store, episodes: world.episodes, edge: world.edge,
                           taps: fresh)
        _ = await full.sync()
        #expect(await full.stagesDerived >= 12 * 3 + 12, "a fresh log stages every series, season and film")
        #expect(world.edge.state.withLock(\.writes) == writes, "and finds nothing the incremental sync left unwritten")
        #expect(handed(fresh) == incremental, "the same commands, derived from nothing")
    }
}

/// The den-core boundary's share of the TV's library work at real size, for the library-columns decision. Off unless
/// `DEN_COLUMNS_BENCH=1`: it prints timings rather than asserting them.
extension LibrarySyncCostTests {
    private static var benching: Bool { ProcessInfo.processInfo.environment["DEN_COLUMNS_BENCH"] == "1" }

    private static func report(_ label: String, wall: Duration, _ tally: SyncCoreTally) -> String {
        let cost = tally.cost
        func ms(_ d: Duration) -> String { String(format: "%.1f ms", Double(d.components.attoseconds) / 1e15
            + Double(d.components.seconds) * 1000) }
        return "columns-bench: \(label): wall \(ms(wall)), den-core \(tally.total) calls, \(cost.bytes / 1024) KiB, "
            + "boundary \(ms(cost.total)) (encode \(ms(cost.encode)), evaluate \(ms(cost.evaluate)), "
            + "decode \(ms(cost.decode))), by op \(tally.byOp)"
    }

    /// The process's physical footprint, in MiB: what the system charges it for, as Xcode's memory gauge shows.
    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .nan
    }

    private func tallied(_ label: String, _ body: () async -> Void) async {
        let tally = SyncCoreTally()
        let clock = ContinuousClock()
        let before = Self.footprint()
        let start = clock.now
        await SyncCoreTally.$current.withValue(tally) { await body() }
        let wall = clock.now - start
        print(Self.report(label, wall: wall, tally)
            + String(format: ", footprint %.0f MiB (%+.0f)", Self.footprint(), Self.footprint() - before))
    }

    @Test("den-core boundary share of a sync at real size", .enabled(if: benching))
    func test_columnsBaselineSync() async throws {
        for run in 0..<3 {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("columns-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try await library(series: 500, films: 500,
                                          at: directory.appendingPathComponent("library.sqlite").path)
            let episodes = try episodes(series: 500)
            let edge = FakeLibraryEdge(missing: true)
            let first = try log(in: directory, store: store, episodes: episodes, edge: edge, taps: Taps())
            await tallied("run \(run) first sync (stage + write every document)") { _ = await first.sync() }
            await tallied("run \(run) quiet sync") { _ = await first.sync() }
            var reopened: LibraryLog?
            await tallied("run \(run) open the log") {
                reopened = try? log(in: directory, store: store, episodes: episodes, edge: edge, taps: Taps())
            }
            let fresh = try #require(reopened)
            await tallied("run \(run) reopened log sync") { _ = await fresh.sync() }
            let other = directory.appendingPathComponent("fresh")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let derived = try log(in: other, store: store, episodes: episodes, edge: edge, taps: Taps())
            await tallied("run \(run) fresh log full pass (pull + reconcile every document)") { _ = await derived.sync() }
        }
    }

    @Test("den-core boundary share of series progress for 500 series", .enabled(if: benching))
    func test_columnsBaselineSeriesProgress() async throws {
        // Each series its own layout (1–4 seasons of 8–20 episodes) and watched count, so few answers are shared.
        func seasons(_ series: Int) -> [Season] {
            (1...(1 + series % 4)).map {
                Season(id: TMDBID($0), seasonNumber: $0, name: "S\($0)", overview: "", posterPath: nil,
                       episodeCount: 8 + (series / 4) % 13, airDate: nil)
            }
        }
        func watched(_ series: Int) -> Int { series % 37 }
        for run in 0..<3 {
            SeriesProgress.resetPolicyCacheForTesting()
            await tallied("run \(run) x/y + next episode for 500 series, cold cache") {
                for series in 0..<500 {
                    let layout = seasons(series)
                    let per = layout[0].episodeCount
                    let state = SeriesProgress.state(seasons: layout, lastAired: nil) { season, episode in
                        (season - 1) * per + episode <= watched(series)
                    }
                    if let next = state.nextUp {
                        _ = SeriesProgress.episode(after: next, in: layout)
                    }
                }
            }
            await tallied("run \(run) same 500 series, warm cache") {
                for series in 0..<500 {
                    let layout = seasons(series)
                    let per = layout[0].episodeCount
                    _ = SeriesProgress.state(seasons: layout, lastAired: nil) { season, episode in
                        (season - 1) * per + episode <= watched(series)
                    }
                }
            }
        }
    }
}

extension LibrarySyncCostTests {
    @Test("a sent removal crossing the 120-second edge invalidates the pending-target cache")
    func test_removalSendExpiryInvalidatesPendingTargets() async throws {
        let world = try await world(series: 2, films: 2)
        defer { try? FileManager.default.removeItem(at: world.directory) }
        try await connectDelivery(world.log)
        let sent = at(2_000_000)
        await world.log.setRemovalsSent(["simkl:42": [sent]])

        let before = await timed {
            await world.log.heldRemovals(provider: "simkl", account: "42", now: sent.addingTimeInterval(119))
        }
        #expect(before.core == Self.pendingQuery)
        let stillBefore = await timed {
            await world.log.heldRemovals(provider: "simkl", account: "42", now: sent.addingTimeInterval(119.5))
        }
        #expect(stillBefore.core.isEmpty, "the unchanged delivery state reuses its answer")

        let expired = await timed {
            await world.log.heldRemovals(provider: "simkl", account: "42", now: sent.addingTimeInterval(120))
        }
        #expect(expired.core == Self.pendingQuery, "the removal leaving the delivery state re-asks")
    }

    /// One read of the held documents for delivery: `pending_targets_v4`, and when its answer may next change.
    static let pendingQuery = ["columns_pending": 1, "columns_newest": 1]
}

extension LibrarySyncCostTests {
    /// A settings row moves no title or season row, so the push after it has no episode to stage: it must not walk
    /// the episode store. 600 series, 1,200 season rows, 9,600 episodes.
    @Test("a settings row from another device or this one does not walk the episode store")
    func test_settingsRowsDoNotRestageEpisodes() async throws {
        let seriesCount = Self.bench ? 600 : 50
        let world = try await world(series: seriesCount, films: Self.bench ? 100 : 50)
        defer { try? FileManager.default.removeItem(at: world.directory) }
        let episodes = await world.episodes.episodeStates().count
        #expect(episodes == seriesCount * Self.episodesPerSeries)
        func staged(_ body: () async throws -> Void) async rethrows -> (states: Int, passes: Int) {
            let states = await world.log.episodeStatesStaged
            let passes = await world.log.libraryPasses
            try await body()
            return (await world.log.episodeStatesStaged - states, await world.log.libraryPasses - passes)
        }
        let quiet = await staged { _ = await world.log.sync() }
        #expect(quiet.states == 0, "nothing moved: \(quiet)")

        // Another device's heartbeat, as nearly every pull brings one.
        let other = try LibraryLog(store: try SQLiteLibraryStore(path: world.directory.appendingPathComponent("other.sqlite").path),
                                   client: LibraryLogClient(http: world.edge, baseURL: URL(string: "https://edge.example")!,
                                                            keys: keys),
                                   keys: keys, device: "bbbbbbbbbbbbbbbb",
                                   statePath: world.directory.appendingPathComponent("other-state.sqlite").path)
        _ = await other.pull()
        let beat = WireStamp(t: 1_800_000_000_000, c: 0, d: "bbbbbbbbbbbbbbbb")
        #expect(try await other.writeV3Exact(.settings(SettingsRow(schema: 2, name: "prefs", values: [
            "theme": WireStamped(.string("dark"), at: beat),
        ])), basedOn: 0))
        let pulled = await staged { _ = await world.log.sync() }
        print("perf-bench: sync after another device's settings row: episode states staged \(pulled.states), "
            + "whole-library passes \(pulled.passes)")
        #expect(pulled.states == 0, "a settings row from another device: \(pulled)")

        // This device's own settings write.
        let own = WireStamp(t: 1_800_000_001_000, c: 0, d: device)
        #expect(try await world.log.writeV3Exact(.settings(SettingsRow(schema: 2, name: "subtitles", values: [
            "language": WireStamped(.string("fi"), at: own),
        ])), basedOn: 0))
        let pushed = await staged { _ = await world.log.sync() }
        print("perf-bench: sync after this device's settings write: episode states staged \(pushed.states), "
            + "whole-library passes \(pushed.passes)")
        #expect(pushed.states == 0, "a settings row this device wrote: \(pushed)")

        // An episode edit is still staged and written.
        let writes = world.edge.state.withLock(\.writes)
        await world.episodes.edit(0) { state in
            state.progress = 0.5
            state.progressAt = at(300_000)
            state.wireRow = nil
        }
        let edited = await staged { _ = await world.log.sync() }
        #expect(edited.states == episodes, "an edit moves the episode store, so it is staged: \(edited)")
        #expect(world.edge.state.withLock(\.writes) == writes + 1, "the edited season is written")
    }
}
