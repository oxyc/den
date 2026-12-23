import Compression
import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import SQLite3
import Testing
// swiftlint:disable file_length
@testable import Den

private actor ScheduledSleepGate {
    private var entries = 0
    private var durations: [Duration] = []
    private var enteredWaiter: (target: Int, continuation: CheckedContinuation<Void, Never>)?
    private var sleep: (id: UUID, continuation: CheckedContinuation<Void, any Error>)?

    var entryCount: Int { entries }
    var lastDuration: Duration? { durations.last }

    func wait(_ duration: Duration) async throws {
        guard duration > .zero else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                entries += 1
                durations.append(duration)
                sleep = (id, continuation)
                if let waiter = enteredWaiter, entries >= waiter.target {
                    enteredWaiter = nil
                    waiter.continuation.resume()
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func waitUntilEntered(after prior: Int) async {
        guard entries <= prior else { return }
        await withCheckedContinuation { enteredWaiter = (prior + 1, $0) }
    }

    func release() {
        let held = sleep
        sleep = nil
        held?.continuation.resume()
    }

    private func cancel(_ id: UUID) {
        guard sleep?.id == id else { return }
        let held = sleep
        sleep = nil
        held?.continuation.resume(throwing: CancellationError())
    }
}

private actor OneShotBatchGate {
    private var armed = false
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func arm() { armed = true }

    func holdIfArmed() async {
        guard armed else { return }
        armed = false
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() {
        entered = false
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class PlaybackTimingEdge: HTTPClient, @unchecked Sendable {
    let log = LogEdge()
    let batchGate = OneShotBatchGate()

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.httpMethod == "POST", request.url?.path.hasSuffix("/batch") == true {
            await batchGate.holdIfArmed()
        }
        return try await log.data(for: request)
    }
}

/// The TV played an episode on a household split into profiles, and its progress went to the household
/// instead of the Owner's library, where Den Web reads Continue Watching and what is playing.
@MainActor
@Suite("Playback on a split household")
// swiftlint:disable:next type_body_length
struct SplitHouseholdPlaybackTests {
    private actor MutationGate {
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

    @Test("a live split replaces an already-running legacy profile coordinator")
    func liveSplitPromotesLegacyCoordinator() {
        #expect(AppModel.shouldStartPersistentProfileActivation(
            hasPersistentSessions: false, hasCoordinator: true, activationRunning: false,
            householdProfileAware: true, gate: .unavailable
        ))
        #expect(AppModel.shouldStartPersistentProfileActivation(
            hasPersistentSessions: false, hasCoordinator: true, activationRunning: false,
            householdProfileAware: false, gate: .enabled
        ))
        #expect(!AppModel.shouldStartPersistentProfileActivation(
            hasPersistentSessions: false, hasCoordinator: true, activationRunning: false,
            householdProfileAware: false, gate: .unavailable
        ))
        #expect(!AppModel.shouldStartPersistentProfileActivation(
            hasPersistentSessions: true, hasCoordinator: true, activationRunning: false,
            householdProfileAware: true, gate: .enabled
        ))
        #expect(!AppModel.shouldStartPersistentProfileActivation(
            hasPersistentSessions: false, hasCoordinator: true, activationRunning: true,
            householdProfileAware: true, gate: .enabled
        ))
    }

    private let ownerID = "00112233445566778899aabbccddeeff"
    private let kidID = "11112222333344445555666677778888"
    private let householdKey = Data(repeating: 0x55, count: 32)
    private let ownerKey = Data(repeating: 0x11, count: 32)
    private let film = MediaIdentifier(550, .movie)
    private let series = MediaIdentifier(213344, .tv)

    @Test("a split household activates the profiles even with no remote gate, whatever the gate says")
    func householdTopologyActivatesProfiles() {
        let name = "split-activation-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let fresh = ProfileSelectionStore(defaults: defaults)
        for gate in [ConfigModel.ProfileGate.unavailable, .disabled, .enabled] {
            #expect(AppModel.profileActivation(gate, selection: fresh, hasPersistedVisits: false,
                                               householdProfileAware: true) == .full, "\(gate)")
        }
        #expect(AppModel.profileActivation(.unavailable, selection: fresh, hasPersistedVisits: false) == .inactive)
    }

    @Test("TV playback lands in the Owner library, as Den Web reads it, and nothing profile-scoped in the household")
    func playbackGoesToTheOwnerLibrary() async throws {
        try await withRetiredSQLiteFixture({ try Rig(householdKey: householdKey) }) { rig in
        let household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let owner = LibraryWire.Keys(libraryKey: SymmetricKey(data: ownerKey))
        // The TV's own library from before the split, which it must not write into the household.
        await rig.legacy.library.addToWatchlist(MediaItem(identifier: MediaIdentifier(603, .movie), title: "The Matrix",
                                                          overview: "", posterPath: nil, backdropPath: nil,
                                                          voteAverage: 0, releaseDate: nil))
        let directory = try directoryRow(keys: household)
        rig.edge.serve(household.id, k: directory.k, v: directory.v)
        rig.edge.setWireMinimum(household.id, 5)

        await rig.householdSync.sync()
        let snapshot = await rig.householdSync.currentProfileDirectorySnapshot()
        guard case .valid = snapshot.state else {
            Issue.record("the household's directory did not authenticate")
            return
        }
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.model, owner: rig.legacy, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors, persistentSessions: rig.sessions,
            directorySnapshot: snapshot)
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateOwner() == .activated)
        #expect(rig.model.activeProfile.identity.rawValue == ownerID)

        // What `PlayerView.persistProgress` writes, to the profile that admitted the play.
        let target = PlaybackProgressTarget(rig.model.activeProfile)
        await target.library?.updateProgress(film, to: 0.4, timeSeconds: 2121)
        target.episodes?.record(series: series, season: 2, episode: 10, fraction: 0.5, timeSeconds: 1300)
        await rig.sessions.sync()

        let ownerRows = rig.edge.opened(owner.id, keys: owner)
        let filmDocument = try #require(ownerRows.compactMap(\.row?.document)
            .first { $0.name == "title:movie:\(film.id.rawValue)" })
        #expect(filmDocument.body["resume"] != nil, "Den Web's Continue Watching reads the resume position")
        #expect(ownerRows.contains { $0.name == "season:tv:\(series.id.rawValue):2" })

        let householdNames = Set(rig.edge.opened(household.id, keys: household).map(\.name))
        let scoped = householdNames.filter { name in
            ["title:", "season:", "dlv:", "rec:", "ep:", "set:deliver:"].contains { name.hasPrefix($0) }
                || name == "set:prefs" || name == "set:trackers"
        }
        #expect(scoped.isEmpty, "the household took profile rows: \(scoped.sorted())")
        }
    }

    /// The assistant read a three-day-old Continue Watching: once the household split, the TV built the projection from
    /// Owner's log, which holds no read connection, so it published nothing. The connection is the household's row
    /// (profiles-v1 §6.1); the lists are Owner's (assistant-v1 §15 *Publishing*).
    @Test("an assistant that may read gets Owner's lists, published under the household it was connected to")
    func assistantReadsOwnersLists() async throws {
        try await withRetiredSQLiteFixture({ try Rig(householdKey: householdKey) }) { rig in
        let household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let directory = try directoryRow(keys: household)
        rig.edge.serve(household.id, k: directory.k, v: directory.v)
        let grant = "d7047d7faa4c6f77e1919c132bb6bd9f"
        let readKey = Data(repeating: 0x42, count: 32)
        let read = try LibraryWire.seal(.settings(Self.readRow(grant: grant, key: readKey)), keys: household)
        rig.edge.serve(household.id, k: read.k, v: read.v)
        rig.edge.setWireMinimum(household.id, 5)

        await rig.householdSync.sync()
        let snapshot = await rig.householdSync.currentProfileDirectorySnapshot()
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.model, owner: rig.legacy, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors, persistentSessions: rig.sessions,
            directorySnapshot: snapshot)
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateOwner() == .activated)
        await rig.model.activeProfile.library.addToWatchlist(MediaItem(identifier: film, title: "Fight Club",
                                                                       overview: "", posterPath: nil,
                                                                       backdropPath: nil, voteAverage: 0,
                                                                       releaseDate: nil))
        await rig.sessions.sync()

        let publisher = try #require(await rig.sessions.assistantPublisher())
        await publisher.publish()

        let put = try #require(rig.edge.assistant.first { $0.method == "PUT" }, "nothing was published")
        #expect(put.path == "/assistant/projection/\(grant)")
        #expect(put.member?.hasPrefix(household.id + ":") == true, "sent as a member of the household")
        let view = try Self.openProjection(try #require(put.body), key: readKey, library: household.id, grant: grant)
        #expect(view["library"] as? String == household.id)
        let titles = try #require(view["titles"] as? [[Any]])
        let watchlist = try #require(view["watchlist"] as? [[Any]])
        let listed = watchlist.compactMap { ($0.first as? Int).map { titles[$0] } }
        #expect(listed.contains { $0.first as? String == "movie" && $0.last as? Int == film.id.rawValue },
                "Owner's watchlist is what the assistant reads")
        }
    }

    /// What an assistant asked was never applied: once the household split, the TV drained from Owner's log, which holds
    /// no grant, so it never asked den-edge for the queue. The connection and its queue are the household's
    /// (profiles-v1 §6.1); the change and its applied entry are Owner's (§4, §6.1).
    @Test("an assistant's request in the household's queue is applied to Owner's library, and recorded there")
    func assistantWritesApplyToOwner() async throws {
        try await withRetiredSQLiteFixture({ try Rig(householdKey: householdKey) }) { rig in
        let household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let owner = LibraryWire.Keys(libraryKey: SymmetricKey(data: ownerKey))
        let directory = try directoryRow(keys: household)
        rig.edge.serve(household.id, k: directory.k, v: directory.v)
        let connection = try AssistantConnection(library: household.id)
        for row in connection.rows {
            let sealed = try LibraryWire.seal(.settings(row), keys: household)
            rig.edge.serve(household.id, k: sealed.k, v: sealed.v)
        }
        rig.edge.setWireMinimum(household.id, 5)
        rig.edge.queueAssistant(try connection.seal(seen: film))

        await rig.householdSync.sync()
        let snapshot = await rig.householdSync.currentProfileDirectorySnapshot()
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.model, owner: rig.legacy, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors, persistentSessions: rig.sessions,
            directorySnapshot: snapshot)
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateOwner() == .activated)
        let ownerLibrary = rig.model.activeProfile.library
        // Owner's library as a split leaves it: at den-edge, with something in it.
        await ownerLibrary.addToWatchlist(MediaItem(identifier: MediaIdentifier(603, .movie), title: "The Matrix",
                                                    overview: "", posterPath: nil, backdropPath: nil,
                                                    voteAverage: 0, releaseDate: nil))
        await rig.sessions.sync()

        // Owner's log alone holds no grant: its drainer never asks for the queue.
        let alone = try #require(await rig.model.activeProfile.librarySync?.assistantDrainer())
        #expect(await alone.drain() == false)
        #expect(rig.edge.assistant.isEmpty)

        let drainer = try #require(await rig.sessions.assistantDrainer())
        #expect(await drainer.drain(), "the household's queue was not applied")
        #expect(ownerLibrary.isWatched(film), "Seen lands in Owner's library")
        let calls = rig.edge.assistant
        #expect(calls.map(\.path) == ["/assistant/drain", "/assistant/ack"])
        #expect(calls.allSatisfy { $0.member?.hasPrefix(household.id + ":") == true }, "as a member of the household")

        await rig.sessions.sync()
        let ownerNames = Set(rig.edge.opened(owner.id, keys: owner).map(\.name))
        #expect(ownerNames.contains("set:assistant-applied"), "the applied entry is Owner's")
        #expect(ownerNames.contains("title:movie:\(film.id.rawValue)"))
        let householdNames = Set(rig.edge.opened(household.id, keys: household).map(\.name))
        #expect(!householdNames.contains("set:assistant-applied"))
        #expect(!householdNames.contains("title:movie:\(film.id.rawValue)"))
        }
    }

    @Test("a refused SQLite commit stays queued without a receipt or notice, then recovers exactly once")
    // swiftlint:disable:next function_body_length
    func assistantWriteWaitsForDurableSQLite() async throws {
        try await withRetiredSQLiteFixture({ try Rig(householdKey: householdKey) }) { rig in
        let household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let directory = try directoryRow(keys: household)
        rig.edge.serve(household.id, k: directory.k, v: directory.v)
        let connection = try AssistantConnection(library: household.id)
        for row in connection.rows {
            let sealed = try LibraryWire.seal(.settings(row), keys: household)
            rig.edge.serve(household.id, k: sealed.k, v: sealed.v)
        }
        rig.edge.setWireMinimum(household.id, 5)
        rig.edge.queueAssistant(try connection.seal(seen: film))

        await rig.householdSync.sync()
        let snapshot = await rig.householdSync.currentProfileDirectorySnapshot()
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.model, owner: rig.legacy, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors, persistentSessions: rig.sessions,
            directorySnapshot: snapshot)
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateOwner() == .activated)
        await rig.model.activeProfile.library.addToWatchlist(MediaItem(
            identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        await rig.sessions.sync()
        await rig.sessions.sync()

        // A newly-opened split log may need one queue pass to prove both household and Owner rows reached head.
        // Use a retired effect authority during that preparation so it cannot perform or acknowledge the request.
        let warming = try #require(await rig.sessions.assistantDrainer(
            authority: "warming", isCurrent: { false }
        ))
        #expect(await warming.drain() == false)
        #expect(rig.edge.assistant.map(\.path) == ["/assistant/drain"])
        let drainer = try #require(await rig.sessions.assistantDrainer(
            authority: "active", isCurrent: { true }
        ))
        var notices: [AssistantDrainer.Applied] = []
        drainer.onApplied = { notices.append($0) }
        let gate = MutationGate()
        let item = MediaItem(identifier: film, title: "Fight Club", overview: "", posterPath: nil,
                             backdropPath: nil, voteAverage: 8, releaseDate: nil)
        rig.model.activeProfile.library.resolveDisplay = { _ in await gate.resolve(item) }
        let firstDrain = Task { await drainer.drain() }
        await gate.waitUntilStarted() // the drainer has read both logs to their heads before resolving the title

        let database = rig.root.appendingPathComponent("profiles/\(ownerID)/library.sqlite").path
        var blocker: OpaquePointer?
        #expect(sqlite3_open(database, &blocker) == SQLITE_OK)
        defer { sqlite3_close(blocker) }
        #expect(sqlite3_exec(blocker, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK)
        await gate.resume()

        #expect(await firstDrain.value == false)
        #expect(notices.isEmpty)
        #expect(rig.edge.assistant.map(\.path) == ["/assistant/drain", "/assistant/drain"],
                "the refused request was not acknowledged")
        #expect(await rig.model.activeProfile.library.store.item(film) == nil)

        #expect(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
        let refusedReadback = try SQLiteLibraryStore(path: database)
        #expect(await refusedReadback.item(film) == nil, "reopening proves the refused mutation never landed")

        rig.model.activeProfile.library.resolveDisplay = { _ in item }
        #expect(await drainer.drain())
        #expect(notices.count == 1)
        #expect(rig.edge.assistant.map(\.path) == [
            "/assistant/drain", "/assistant/drain", "/assistant/drain", "/assistant/ack",
        ])
        #expect(await drainer.drain() == false)
        #expect(notices.count == 1, "an empty follow-up drain cannot repeat the effect")
        let recovered = try SQLiteLibraryStore(path: database)
        #expect(await recovered.item(film)?.status.value == .watched)
        let recoveredEvents = try await recovered.trackerEvents()
        #expect(recoveredEvents.filter {
            $0.after.title?.title == WireTitle(type: .movie, id: film.id.rawValue)
        }.count == 1,
                "recovery journals the intended effect once")
        }
    }

    /// Hearth receipts use the household drop-box and queue, but both their ordinary progress effects and replay
    /// records belong to Owner. Network and ack failures must leave them retryable without applying either twice.
    @Test("managed movie and episode completions recover offline, persist once, and route to Owner")
    // swiftlint:disable:next function_body_length
    func managedPlaybackReceiptsRecoverDurably() async throws {
        try await withRetiredSQLiteFixture({ try Rig(householdKey: householdKey) }) { rig in
        let household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let owner = LibraryWire.Keys(libraryKey: SymmetricKey(data: ownerKey))
        let connection = try AssistantConnection(library: household.id)
        let movieReceipt = AssistantConnection.id(Data("managed-movie".utf8))
        let episodeReceipt = AssistantConnection.id(Data("managed-episode".utf8))
        rig.edge.queuePlaybackReceipt(try connection.sealPlayback(
            id: movieReceipt, title: film, position: 3_300, duration: 3_600, completed: true
        ))
        rig.edge.queuePlaybackReceipt(try connection.sealPlayback(
            id: episodeReceipt, title: series, season: 2, episode: 3,
            position: 1_320, duration: 2_400, completed: false
        ))
        let directory = try directoryRow(keys: household)
        rig.edge.serve(household.id, k: directory.k, v: directory.v)
        for row in connection.rows {
            let sealed = try LibraryWire.seal(.settings(row), keys: household)
            rig.edge.serve(household.id, k: sealed.k, v: sealed.v)
        }
        rig.edge.setWireMinimum(household.id, 5)

        await rig.householdSync.sync()
        let snapshot = await rig.householdSync.currentProfileDirectorySnapshot()
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.model, owner: rig.legacy, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors, persistentSessions: rig.sessions,
            directorySnapshot: snapshot)
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateOwner() == .activated)
        let ownerLibrary = rig.model.activeProfile.library
        let film = film
        ownerLibrary.resolveDisplay = { id in
            guard id == film else { return nil }
            return MediaItem(identifier: id, title: "Fight Club", overview: "", posterPath: nil,
                             backdropPath: nil, voteAverage: 8, releaseDate: nil)
        }
        // Establish the fresh Owner log before a receipt asks both halves of the split to reach their heads.
        await ownerLibrary.addToWatchlist(MediaItem(
            identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        ))
        await rig.sessions.sync()
        await rig.sessions.sync()

        let drainer = try #require(await rig.sessions.playbackReceiptDrainer(
            authority: "managed-receipts", isCurrent: { true }
        ))
        #expect(rig.edge.assistant.map(\.path).contains("/assistant/dropbox"),
                "the production path publishes the receipt key before it drains")
        rig.edge.playbackReceiptsUnavailable = true
        #expect(await drainer.drainOutcome() == .pending(.transport))
        #expect(await ownerLibrary.store.item(film) == nil)
        #expect(rig.model.activeProfile.episodeProgress.playbackReceipt(
            series: series, season: 2, episode: 3
        ) == nil)

        rig.edge.playbackReceiptsUnavailable = false
        rig.edge.failNextPlaybackReceiptAck = true
        #expect(await drainer.drainOutcome(retry: true) == .pending(.acknowledgement),
                "both retained receipts apply, but remain visibly retryable until ack")
        let movie = try #require(await ownerLibrary.store.item(film))
        #expect(movie.progress.value == 1)
        #expect(movie.timeSeconds == 3_300)
        let episode = try #require(rig.model.activeProfile.episodeProgress.playbackReceipt(
            series: series, season: 2, episode: 3
        ))
        #expect(episode.progress == 0.55)
        #expect(episode.seconds == 1_320)

        // The failed ack redelivers both ciphertexts. Their durable replay records suppress both effects, then ack.
        #expect(await drainer.drainOutcome(retry: true) == .alreadyApplied,
                "one explicit retry accepts durable replay readback and recovers")
        #expect(rig.edge.playbackReceipts.map(\.path) == [
            "/playback/receipts/drain", "/playback/receipts/drain", "/playback/receipts/ack",
            "/playback/receipts/drain", "/playback/receipts/ack",
        ])
        #expect(rig.edge.playbackReceipts.allSatisfy {
            $0.member?.hasPrefix(household.id + ":") == true
        })
        // Ordinary playback progress is telemetry, not an explicit Seen intent: LibraryModel.updateProgress does
        // not journal a TrackerEvent, and EpisodeProgressStore.record does not enter markEpisodes' intent journal.
        // Prove idempotence at the actual progress boundary by retaining the same stamps and values on redelivery.
        let redeliveredMovie = try #require(await ownerLibrary.store.item(film))
        #expect(redeliveredMovie.progress == movie.progress)
        #expect(redeliveredMovie.timeSeconds == movie.timeSeconds)
        #expect(rig.model.activeProfile.episodeProgress.playbackReceipt(
            series: series, season: 2, episode: 3
        ) == episode)

        let profileRoot = rig.root.appendingPathComponent("profiles/\(ownerID)", isDirectory: true)
        let reopenedMovie = try SQLiteLibraryStore(path: profileRoot.appendingPathComponent("library.sqlite").path)
        let durableMovie = try #require(await reopenedMovie.item(film))
        #expect(durableMovie.progress.value == 1)
        #expect(durableMovie.timeSeconds == 3_300)
        let readbackName = "managed-receipt-readback-\(UUID())"
        let readbackDefaults = try #require(UserDefaults(suiteName: readbackName))
        defer { readbackDefaults.removePersistentDomain(forName: readbackName) }
        let reopenedEpisodes = EpisodeProgressStore(
            path: profileRoot.appendingPathComponent("episodes.sqlite").path, defaults: readbackDefaults
        )
        let durableEpisode = try #require(reopenedEpisodes.playbackReceipt(
            series: series, season: 2, episode: 3
        ))
        #expect(durableEpisode.progress == 0.55)
        #expect(durableEpisode.seconds == 1_320)

        await rig.sessions.sync()
        let ownerNames = Set(rig.edge.opened(owner.id, keys: owner).map(\.name))
        #expect(ownerNames.contains("set:playback-receipts-applied"))
        #expect(ownerNames.contains("title:movie:\(film.id.rawValue)"))
        #expect(ownerNames.contains("season:tv:\(series.id.rawValue):2"))
        let householdNames = Set(rig.edge.opened(household.id, keys: household).map(\.name))
        #expect(!householdNames.contains("set:playback-receipts-applied"))
        #expect(!householdNames.contains("title:movie:\(film.id.rawValue)"))
        #expect(!householdNames.contains("season:tv:\(series.id.rawValue):2"))
        }
    }

    /// An assistant connection made at consent (assistant-v1 §5), and a request den-mcp seals with it (§4): a drop-box
    /// key and a grant that may change the library, each fresh from CryptoKit.
    private struct AssistantConnection {
        let library: String
        let dropbox: XWingMLKEM768X25519.PrivateKey
        let grantKey = Curve25519.Signing.PrivateKey()
        let now = Int64(Date().timeIntervalSince1970 * 1000)

        init(library: String) throws {
            self.library = library
            dropbox = try XWingMLKEM768X25519.PrivateKey.generate()
        }

        var grant: String { Self.id(grantKey.publicKey.rawRepresentation) }

        var rows: [SettingsRow] {
            let stamp = WireStamp(t: now, c: 0, d: "a1b2c3d4e5f60718")
            let kid = Self.id(dropbox.publicKey.rawRepresentation)
            let record = #"{"cap":100,"client":"Claude","createdAt":\#(now),"expiresAt":\#(now + 30 * 86_400_000),"#
                + #""ops":["rate","seen","watchlist_add","watchlist_remove"],"#
                + #""pk":"\#(Self.base64url(grantKey.publicKey.rawRepresentation))","revokedAt":null,"v":1}"#
            return [
                SettingsRow(schema: 2, name: "assistant",
                            values: ["dropbox.\(kid)": WireStamped(.string(Self.base64url(dropbox.seedRepresentation)),
                                                                   at: stamp)]),
                SettingsRow(schema: 2, name: "assistant-grants", values: [grant: WireStamped(.string(record), at: stamp)]),
            ]
        }

        /// `seen` on a film, made a second ago.
        func seal(seen title: MediaIdentifier) throws -> String {
            let message = Data((#"{"args":{"title":{"id":\#(title.id.rawValue),"type":"movie"},"value":true},"#
                + #""at":\#(now - 1000),"grant":"\#(grant)","id":"\#(Self.id(Data(UUID().uuidString.utf8)))","#
                + #""library":"\#(library)","op":"seen","v":1}"#).utf8)
            let signature = try grantKey.signature(for: Data("den/assistant/sig/v1".utf8) + [0] + message)
            var sender = try HPKE.Sender(recipientKey: dropbox.publicKey,
                                         ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
                                         info: Data("den/assistant/v1".utf8))
            let sealed = try sender.seal(signature + message, authenticating: Data(library.utf8))
            return Self.base64url(sender.encapsulatedKey + sealed)
        }

        /// A terminal managed-playback callback sealed exactly as Hearth does (playback-receipts-v1 §3).
        func sealPlayback(id: String, title: MediaIdentifier, season: Int? = nil, episode: Int? = nil,
                          position: Int, duration: Int, completed: Bool) throws -> String {
            var receipt: [String: Any] = [
                "v": 1, "library": library, "kid": Self.id(dropbox.publicKey.rawRepresentation), "id": id,
                "title": ["type": title.mediaType.rawValue, "id": title.id.rawValue],
                "positionSeconds": position, "durationSeconds": duration, "completed": completed,
                "endedAt": now - 1_000, "expiresAt": now + 86_400_000,
            ]
            if let season { receipt["season"] = season }
            if let episode { receipt["episode"] = episode }
            let message = try JSONSerialization.data(
                withJSONObject: receipt, options: [.sortedKeys, .withoutEscapingSlashes]
            )
            var sender = try HPKE.Sender(recipientKey: dropbox.publicKey,
                                         ciphersuite: .XWingMLKEM768X25519_SHA256_AES_GCM_256,
                                         info: Data("den/playback-receipt/v1".utf8))
            let sealed = try sender.seal(message, authenticating: Data(library.utf8))
            return Self.base64url(sender.encapsulatedKey + sealed)
        }

        /// The first 16 bytes of SHA-256, as hex: a key's id (§3).
        static func id(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
        }

        static func base64url(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
    }

    /// A read-only connection's record (assistant-v1 §15), made now.
    static func readRow(grant: String, key: Data) -> SettingsRow {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let encoded = key.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let record = #"{"client":"Claude","createdAt":\#(now),"expiresAt":\#(now + 30 * 86_400_000),"#
            + #""key":"\#(encoded)","revokedAt":null,"v":1}"#
        return SettingsRow(schema: 2, name: "assistant-read",
                           values: [grant: WireStamped(.string(record), at: WireStamp(t: now, c: 0, d: "a1b2c3d4e5f60718"))])
    }

    /// The compact form of a published set, opened as den-mcp opens it (assistant-v1 §15 *Sealing in parts*).
    static func openProjection(_ body: Data, key: Data, library: String, grant: String) throws -> [String: Any] {
        struct Body: Decodable { let set: String; let parts: [String] }
        let sent = try JSONDecoder().decode(Body.self, from: body)
        var deflated = Data()
        for (index, part) in sent.parts.enumerated() {
            var text = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            text += String(repeating: "=", count: (4 - text.count % 4) % 4)
            let sealed = try #require(Data(base64Encoded: text))
            let aad = Data("den/assistant/projection/v1\0\(library)\0\(grant)\0\(sent.set)\0\(index)\0\(sent.parts.count)".utf8)
            let box = try AES.GCM.SealedBox(combined: sealed)
            deflated += try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        }
        var plain = [UInt8](repeating: 0, count: 4 << 20)
        let size = deflated.withUnsafeBytes { bytes in
            compression_decode_buffer(&plain, plain.count, bytes.bindMemory(to: UInt8.self).baseAddress!,
                                      deflated.count, nil, COMPRESSION_ZLIB)
        }
        try #require(size > 0)
        return try #require(try JSONSerialization.jsonObject(with: Data(plain.prefix(size))) as? [String: Any])
    }

    private func directoryRow(keys: LibraryWire.Keys) throws -> (k: String, v: String) {
        let document = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(ownerID)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(ownerID)","ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{"\(ownerID)":\(entry(ownerID, role: "owner", key: ownerKey.base64EncodedString(), clock: 1)),
          "\(kidID)":\(entry(kidID, role: "kid", key: "IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI=", clock: 10))}}
        """
        let source = Data(document.utf8)
        var compressed = [UInt8](repeating: 0, count: max(4096, source.count * 2))
        let written = source.withUnsafeBytes { bytes in
            compression_encode_buffer(&compressed, compressed.count, bytes.bindMemory(to: UInt8.self).baseAddress!,
                                      source.count, nil, COMPRESSION_ZLIB)
        }
        try #require(written > 0)
        return try LibraryWire.seal(Data([0]) + compressed.prefix(written), name: "profiles", keys: keys)
    }

    private func entry(_ id: String, role: String, key: String, clock: Int) -> String {
        let age = role == "kid" ? "12" : "null"
        let unknown = role == "kid" ? "block" : "allow"
        return """
        {"id":"\(id)","role":"\(role)",
         "display":{"value":{"name":"\(role)"},"at":[\(clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":1,"key":"\(key)"},"at":[\(clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(age),"unknownRatings":"\(unknown)"},"at":[\(clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":false,"at":[\(clock),3,"a1b2c3d4e5f60718"]}}
        """
    }

    /// The TV as `AppModel` builds it: the legacy Owner graph on the household log at wire 5, and the persistent
    /// profile sessions opening each profile library on the same den-edge.
    @MainActor
    private struct Rig: SQLiteBackedTestFixture {
        let edge = LogEdge()
        let name = "split-playback-\(UUID())"
        let defaults: UserDefaults
        let root: URL
        let controls: ParentalControls
        let legacy: ProfileSession
        let householdSync: LibraryLogSync
        let model: HouseholdModel
        let selection: ProfileSelectionStore
        let visitors: VisitorProfileStorage
        let sessions: ProfileLibrarySessions

        init(householdKey: Data) throws {
            defaults = try #require(UserDefaults(suiteName: name))
            root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            controls = ParentalControls(secure: InMemorySecureStore(), defaults: defaults)
            let trackers = WatchSync([])
            let episodes = EpisodeProgressStore(defaults: defaults)
            legacy = ProfileSession(
                identity: .existingOwner,
                store: ExistingProfileStore(library: LibraryModel(store: InMemoryLibraryStore()),
                                            episodeProgress: episodes, watchSync: trackers,
                                            pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
                preferences: UserPreferences(defaults: defaults), ownerPolicy: controls)
            let secure = InMemorySecureStore()
            _ = secure.set(householdKey.base64EncodedString(), for: .libraryKey)
            householdSync = LibraryLogSync(library: legacy.library, episodes: episodes, http: edge,
                                           statePath: root.appendingPathComponent("household.sqlite").path,
                                           secure: secure, defaults: defaults, wireVersion: 5)
            legacy.librarySync = householdSync
            legacy.library.onChange = { [weak householdSync] in householdSync?.scheduleSync() }
            model = HouseholdModel(activeProfile: legacy)
            selection = ProfileSelectionStore(defaults: defaults)
            visitors = try VisitorProfileStorage(root: root.appendingPathComponent("visitor", isDirectory: true),
                                                 defaultsPrefix: name)
            let edge = edge
            let storage = try PersistentProfileStorage(
                root: root.appendingPathComponent("profiles", isDirectory: true), defaultsPrefix: name,
                syncDefaults: defaults, syncFactory: { entry, library, episodes, statePath, _, syncDefaults, _ in
                    LibraryLogSync(library: library, episodes: episodes, http: edge, statePath: statePath,
                                   defaults: syncDefaults, fixedLibraryKey: entry.library.key,
                                   persistenceNamespace: entry.id.rawValue)
                })
            sessions = ProfileLibrarySessions(household: model, householdSync: householdSync, legacyOwner: legacy,
                                              selection: selection, storage: storage, ownerPolicy: controls)
        }

        var sqliteFixtureOwners: [AnyObject] {
            [legacy, householdSync, model, model.activeProfile, sessions]
        }

        var retireSQLiteFixture: () async -> Void {
            { [legacy, householdSync, model, sessions] in
                sessions.suspendForVisitor()
                let active = model.activeProfile
                await active.retireTestFixtureWork()
                if active !== legacy { await legacy.retireTestFixtureWork() }
                await householdSync.retireTestFixtureWork()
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
}

extension SplitHouseholdPlaybackTests {
    private struct LiveTimingFixture: SQLiteBackedTestFixture {
        let edge = PlaybackTimingEdge()
        let sleepGate = ScheduledSleepGate()
        let key = Data(repeating: 0x72, count: 32)
        let root: URL
        let producerSuite: String
        let consumerSuite: String
        let producerDefaults: UserDefaults
        let consumerDefaults: UserDefaults
        let producerLibrary: LibraryModel
        let consumerLibrary: LibraryModel
        let producer: LibraryLogSync
        let consumer: LibraryLogSync

        init() throws {
            let name = "live-timing-\(UUID())"
            root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            producerSuite = "\(name).producer"
            consumerSuite = "\(name).consumer"
            producerDefaults = try #require(UserDefaults(suiteName: producerSuite))
            consumerDefaults = try #require(UserDefaults(suiteName: consumerSuite))
            let producerID = "0000000000000003"
            let consumerID = "0000000000000001"
            producerLibrary = LibraryModel(store: InMemoryLibraryStore(), deviceIdentity: { .init(id: producerID) })
            consumerLibrary = LibraryModel(store: InMemoryLibraryStore(), deviceIdentity: { .init(id: consumerID) })
            producer = LibraryLogSync(
                library: producerLibrary, http: edge,
                statePath: root.appendingPathComponent("producer-log.sqlite").path,
                defaults: producerDefaults, deviceIdentity: { .init(id: producerID) },
                fixedLibraryKey: key, persistenceNamespace: "producer", wireVersion: 4
            )
            consumer = LibraryLogSync(
                library: consumerLibrary, http: edge,
                statePath: root.appendingPathComponent("consumer-log.sqlite").path,
                defaults: consumerDefaults, deviceIdentity: { .init(id: consumerID) },
                fixedLibraryKey: key, persistenceNamespace: "consumer", wireVersion: 4
            )
            let sleepGate = sleepGate
            producer.scheduledSleepForTesting = { try await sleepGate.wait($0) }
            producerLibrary.onChange = { [weak producer] in producer?.scheduleSync() }
        }

        var sqliteFixtureOwners: [AnyObject] {
            [producerLibrary, consumerLibrary, producer, consumer]
        }

        var retireSQLiteFixture: () async -> Void {
            { [producer, consumer] in
                await producer.retireTestFixtureWork()
                await consumer.retireTestFixtureWork()
            }
        }

        var removeSQLiteFixture: () throws -> Void {
            let root = root
            let producerDefaults = producerDefaults
            let consumerDefaults = consumerDefaults
            let producerSuite = producerSuite
            let consumerSuite = consumerSuite
            return {
                try removeSQLiteFixtureRoot(root)
                producerDefaults.removePersistentDomain(forName: producerSuite)
                consumerDefaults.removePersistentDomain(forName: consumerSuite)
            }
        }
    }

    @Test("one lost save stays live through debounced durable replacement and retires on the bound")
    // swiftlint:disable:next function_body_length
    func lostSaveReplacementTiming() async throws {
        try await withRetiredSQLiteFixture({ try LiveTimingFixture() }, operation: { fixture in
            let producerID = "0000000000000003"
            let title = MediaIdentifier(550, .movie)
            // Keep every synthetic publication believable to the production reader's 24-hour future-stamp fence.
            // Starting two minutes behind wall time also leaves the final +90 s authority write in the past.
            // Whole seconds, because the wire keeps stamps to the millisecond and the checks below compare exactly.
            let firstAt = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 120).rounded(.down))

            // PlayerView's first eligible publication records through LibraryModel, asks the ordinary scheduler,
            // then its transition delivery bypasses the debounce.
            #expect(await fixture.producerLibrary.updateProgress(
                title, to: 0.10, timeSeconds: 300, playing: true, at: firstAt, syncsSoon: true
            ))
            fixture.producer.scheduleSync(immediately: true)
            await fixture.producer.scheduledSyncFinishedForTesting()
            await fixture.sleepGate.release()
            await fixture.consumer.sync()
            let first = try #require(fixture.consumer.remotePlays.plays[producerID])
            #expect(first.last == firstAt && first.moving && first.seconds == 300)

            // The 30-second periodic publication really enters LibraryLogSync's five-second debounce, then its
            // delivery fails. The consumer therefore retains the first durable row rather than seeing invented state.
            let failedAt = firstAt.addingTimeInterval(30)
            let failedSleep = await fixture.sleepGate.entryCount
            let batchesBeforeFailure = fixture.edge.log.batches(to: LibraryWire.Keys(
                libraryKey: SymmetricKey(data: fixture.key)
            ).id)
            #expect(await fixture.producerLibrary.updateProgress(
                title, to: 0.11, timeSeconds: 330, playing: true, at: failedAt, syncsSoon: true
            ))
            await fixture.sleepGate.waitUntilEntered(after: failedSleep)
            #expect(await fixture.sleepGate.lastDuration == .seconds(5))
            fixture.edge.log.unreachable = true
            await fixture.sleepGate.release()
            await fixture.producer.scheduledSyncFinishedForTesting()
            fixture.edge.log.unreachable = false
            #expect(fixture.edge.log.batches(to: LibraryWire.Keys(
                libraryKey: SymmetricKey(data: fixture.key)
            ).id) == batchesBeforeFailure)
            #expect(fixture.producer.leftWork, "the failed delivery remains due")

            // The 60-second save debounces too. Hold its batch after the log staged that row, then make another
            // publication due: the overlap path must run once more and durably replace the staged value.
            let replacementAt = firstAt.addingTimeInterval(60)
            let overlapAt = firstAt.addingTimeInterval(61)
            let replacementSleep = await fixture.sleepGate.entryCount
            #expect(await fixture.producerLibrary.updateProgress(
                title, to: 0.12, timeSeconds: 360, playing: true, at: replacementAt, syncsSoon: true
            ))
            await fixture.sleepGate.waitUntilEntered(after: replacementSleep)
            #expect(await fixture.sleepGate.lastDuration == .seconds(5))
            await fixture.edge.batchGate.arm()
            await fixture.sleepGate.release()
            await fixture.edge.batchGate.waitUntilEntered()
            #expect(await fixture.producerLibrary.updateProgress(
                title, to: 0.121, timeSeconds: 361, playing: true, at: overlapAt, syncsSoon: true
            ))
            fixture.producer.scheduleSync(immediately: true)
            await fixture.producer.scheduledTimerFiredForTesting()
            await fixture.edge.batchGate.release()
            await fixture.producer.scheduledSyncFinishedForTesting()
            await fixture.sleepGate.release()
            #expect(fixture.edge.log.batches(to: LibraryWire.Keys(
                libraryKey: SymmetricKey(data: fixture.key)
            ).id) == batchesBeforeFailure + 2, "the held pass and exactly one overlap rerun deliver")

            // This is the mobile/tvOS read path, not timestamp arithmetic over an injected RemotePlays value: a
            // second persisted log pulls the replacement, then both native clock and control predicates consume it.
            await fixture.consumer.sync()
            let observedAt = firstAt.addingTimeInterval(70)
            let replacement = try #require(fixture.consumer.remotePlays.plays[producerID])
            #expect(replacement.last == overlapAt && replacement.seconds == 361)
            #expect(replacement.isActive(now: observedAt))
            #expect(replacement.estimatedSeconds(now: observedAt) == 370)
            #expect(fixture.consumer.remotePlays.exactPlays(now: observedAt).count == 1)
            #expect(fixture.consumer.remotePlays.exactControlPlays(now: observedAt).count == 1)
            let mobile = PairedLibrarySession.RemotePlayback(
                testingTarget: .init(id: producerID, name: "Living room", kind: "tv", seen: overlapAt,
                                     controlVersion: 1),
                identifier: title, title: "Fight Club", fraction: replacement.fraction,
                seconds: replacement.seconds, moving: replacement.moving, lastObservedAt: replacement.last
            )
            #expect(mobile.isPlaying(now: observedAt) && mobile.isLive(now: observedAt))
            #expect(mobile.estimatedSeconds(now: observedAt) == 370)

            // Explicit pause and resume use the same production write path but bypass the debounce. A delivered
            // pause stops the clock at once without removing its usable control, and resume starts it again.
            let pauseAt = firstAt.addingTimeInterval(71)
            #expect(await fixture.producerLibrary.updateProgress(
                title, to: 0.122, timeSeconds: 371, playing: false, at: pauseAt, syncsSoon: true
            ))
            fixture.producer.scheduleSync(immediately: true)
            await fixture.producer.scheduledSyncFinishedForTesting()
            await fixture.sleepGate.release()
            await fixture.consumer.sync()
            let paused = try #require(fixture.consumer.remotePlays.plays[producerID])
            #expect(!paused.moving && paused.isActive(now: pauseAt))
            #expect(paused.estimatedSeconds(now: pauseAt.addingTimeInterval(3)) == 371)
            #expect(fixture.consumer.remotePlays.exactControlPlays(now: pauseAt).count == 1)

            let resumeAt = firstAt.addingTimeInterval(72)
            #expect(await fixture.producerLibrary.updateProgress(
                title, to: 0.123, timeSeconds: 372, playing: true, at: resumeAt, syncsSoon: true
            ))
            fixture.producer.scheduleSync(immediately: true)
            await fixture.producer.scheduledSyncFinishedForTesting()
            await fixture.sleepGate.release()
            await fixture.consumer.sync()
            let resumed = try #require(fixture.consumer.remotePlays.plays[producerID])
            #expect(resumed.moving && resumed.isActive(now: resumeAt.addingTimeInterval(75)))
            #expect(!resumed.isActive(now: resumeAt.addingTimeInterval(76)))
            #expect(fixture.consumer.remotePlays.exactPlays(
                now: resumeAt.addingTimeInterval(75)
            ).count == 1)
            #expect(fixture.consumer.remotePlays.exactPlays(
                now: resumeAt.addingTimeInterval(76)
            ).isEmpty, "an ungraceful stop retires immediately after the inclusive 75-second bound")

            // A profile authority retirement cancels its pending debounced publication. Reactivation advances the
            // generation and only that replacement authority may deliver the already-durable local row.
            let authorityAt = firstAt.addingTimeInterval(90)
            let authoritySleep = await fixture.sleepGate.entryCount
            #expect(await fixture.producerLibrary.updateProgress(
                title, to: 0.13, timeSeconds: 390, playing: true, at: authorityAt, syncsSoon: true
            ))
            await fixture.sleepGate.waitUntilEntered(after: authoritySleep)
            let batchesBeforeRetirement = fixture.edge.log.batches(to: LibraryWire.Keys(
                libraryKey: SymmetricKey(data: fixture.key)
            ).id)
            await fixture.producer.retireTestFixtureWork()
            #expect(fixture.edge.log.batches(to: LibraryWire.Keys(
                libraryKey: SymmetricKey(data: fixture.key)
            ).id) == batchesBeforeRetirement, "retired authority cannot publish late")
            fixture.producer.setProfileRuntimeActive(true)
            fixture.producer.scheduleSync(immediately: true)
            await fixture.producer.scheduledSyncFinishedForTesting()
            #expect(fixture.edge.log.batches(to: LibraryWire.Keys(
                libraryKey: SymmetricKey(data: fixture.key)
            ).id) == batchesBeforeRetirement + 1)
            await fixture.consumer.sync()
            let replacementAuthority = try #require(fixture.consumer.remotePlays.plays[producerID])
            #expect(replacementAuthority.last == authorityAt && replacementAuthority.seconds == 390)
        })
    }

    /// While an episode played, every three-second save was a den-core merge and a re-render of
    /// everything on the episode store, every sync pushed a newer position, and each one moved Owner's log head, so the
    /// assistant rebuilt and put the whole library every 30 s. Ten minutes of playback, as the TV runs it: the player's
    /// tick every 3 s and the assistant pass every 30 s. The reconciliation poll does not sync while the player is up
    /// (`reconciliationDue(playing:)`), so the only syncs are the ones the saves schedule.
    @Test("ten minutes of an episode playing: a save every 30 s, each one delivered, the assistant quiet")
    func playbackCost() async throws {
        try await withRetiredSQLiteFixture({ try await ownerWithReader() }) { playing in
        let run = await playTenMinutes(playing)
        #expect(run.saves == 20, "the first save once the position counts, then one per 30 s")
        // A playing position kept local until the player closed eventually leaves phone and web live state stale:
        // every save while playing still has to reach den-edge. Retention absorbs one failed delivery, not silence.
        #expect(run.scheduled == run.saves, "each playing save schedules its own sync")
        #expect(run.ownerBatches == run.saves, "each position reaches Owner's log: \(run.ownerBatches)")
        #expect(run.tally.byOp["merge"] ?? 0 <= run.saves, "a merge per save at most: \(run.tally.byOp)")
        #expect(run.projections == 0, "no build or put behind the player: \(run.projections)")
        #expect(run.tally.byOp["assistant_grants"] == nil, "no grant check either")
        // Before #399 the same ten minutes were 200 saves, 200 scheduled syncs, 199 merges, 18 projections put and
        // 298 calls; now the calls left are one sync and one merge per save.
        #expect(run.tally.total <= 120, "\(run.tally.total) calls: \(run.tally.byOp)")
        }
    }

    private final class Counter { var value = 0 }

    private struct PlaybackRun {
        var saves = 0
        var scheduled = 0
        var projections = 0
        var ownerBatches = 0
        let tally = SyncCoreTally()
    }

    private struct OwnerWithReader: SQLiteBackedTestFixture {
        let rig: Rig
        let publisher: AssistantPublisher
        let episodes: EpisodeProgressStore

        var sqliteFixtureOwners: [AnyObject] { rig.sqliteFixtureOwners + [publisher, episodes] }
        var retireSQLiteFixture: () async -> Void { rig.retireSQLiteFixture }
        var removeSQLiteFixture: () throws -> Void { rig.removeSQLiteFixture }
        let ownerID: String
    }

    /// Owner's library on a split household, with a reader connected in the household and the lists published.
    private func ownerWithReader() async throws -> OwnerWithReader {
        let rig = try Rig(householdKey: householdKey)
        let household = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let directory = try directoryRow(keys: household)
        rig.edge.serve(household.id, k: directory.k, v: directory.v)
        let read = try LibraryWire.seal(.settings(Self.readRow(grant: "d7047d7faa4c6f77e1919c132bb6bd9f",
                                                          key: Data(repeating: 0x42, count: 32))), keys: household)
        rig.edge.serve(household.id, k: read.k, v: read.v)
        rig.edge.setWireMinimum(household.id, 5)
        await rig.householdSync.sync()
        let coordinator = ProfileCoordinator(
            enabled: true, household: rig.model, owner: rig.legacy, controls: rig.controls,
            selection: rig.selection, visitors: rig.visitors, persistentSessions: rig.sessions,
            directorySnapshot: await rig.householdSync.currentProfileDirectorySnapshot())
        await coordinator.resolvePersistentSelection()
        #expect(await coordinator.activateOwner() == .activated)
        let profile = rig.model.activeProfile
        for n in 1...20 {
            await profile.library.addToWatchlist(MediaItem(identifier: MediaIdentifier(9000 + n, .movie),
                                                           title: "Film \(n)", overview: "", posterPath: nil,
                                                           backdropPath: nil, voteAverage: 0, releaseDate: nil))
        }
        let episodes = profile.episodeProgress
        for n in 1...10 {
            let other = MediaIdentifier(7000 + n, .tv)
            episodes.markEpisode(series: other, season: 1, episode: 1, watched: true)
            episodes.record(series: other, season: 1, episode: 2, fraction: 0.3, timeSeconds: 300)
            // History the journal has moved past: a watch marked, then the episode started again.
            episodes.markEpisode(series: other, season: 1, episode: 3, watched: true)
            episodes.record(series: other, season: 1, episode: 3, fraction: 0.2, timeSeconds: 200)
        }
        await rig.sessions.sync()
        let publisher = try #require(await rig.sessions.assistantPublisher())
        await publisher.publish()
        #expect(rig.edge.assistant.contains { $0.method == "PUT" }, "the reader has the lists before playback")
        return OwnerWithReader(rig: rig, publisher: publisher, episodes: episodes,
                               ownerID: LibraryWire.Keys(libraryKey: SymmetricKey(data: ownerKey)).id)
    }

    /// Ten minutes of S01E02 of `series` playing.
    private func playTenMinutes(_ playing: OwnerWithReader) async -> PlaybackRun {
        let (rig, publisher, episodes) = (playing.rig, playing.publisher, playing.episodes)
        var run = PlaybackRun()
        // What the store would schedule: in the app this is the profile sync's `scheduleSync`.
        let scheduled = Counter()
        episodes.onChange = { scheduled.value += 1 }
        let puts = rig.edge.assistant.filter { $0.method == "PUT" }.count
        let batches = rig.edge.batches(to: playing.ownerID)
        var periodic = PlaybackProgressPersistencePolicy.Cadence()
        let start = ContinuousClock.now
        await SyncCoreTally.$current.withValue(run.tally) {
            for tick in 1...200 {
                let now = start.advanced(by: PlaybackProgressPersistencePolicy.pollInterval * tick)
                let seconds = Double(tick * 3)
                // What `PlayerView`'s progress task does on each tick.
                if periodic.due(at: now) {
                    let before = scheduled.value
                    episodes.record(series: series, season: 1, episode: 2, fraction: seconds / 3000,
                                    timeSeconds: seconds, playing: true,
                                    syncsSoon: PlaybackProgressPersistencePolicy.delivers(periodic: true,
                                                                                          playing: true))
                    periodic.saved(at: now)
                    run.saves += 1
                    // What the scheduled sync does once its debounce ends.
                    if scheduled.value > before { await rig.sessions.sync() }
                }
                // The assistant's pass with the player up.
                guard tick.isMultiple(of: 10) else { continue }
                await publisher.publish(heartbeatOnly: true)
            }
        }
        run.scheduled = scheduled.value
        run.projections = rig.edge.assistant.filter { $0.method == "PUT" }.count - puts
        run.ownerBatches = rig.edge.batches(to: playing.ownerID) - batches
        return run
    }
}
