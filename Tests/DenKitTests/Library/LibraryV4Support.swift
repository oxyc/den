import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

/// What the library v4 suites share: one library key, one device, the titles they use, and the ways a test reaches a
/// library — opened on a fake den-edge, written to by another device, or prepared for tracker delivery.
protocol LibraryV4Testing {}

extension LibraryV4Testing {
    var keys: LibraryWire.Keys { LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32))) }
    var dune: MediaIdentifier { MediaIdentifier(693134, .movie) }
    var severance: MediaIdentifier { MediaIdentifier(95396, .tv) }
    var device: String { "aaaaaaaaaaaaaaaa" }
    func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_789_000_000 + seconds) }

    func log(_ edge: FakeLibraryEdge, store: any LibraryStore = InMemoryLibraryStore(),
             episodes: FakeEpisodes? = nil, settings: (any SettingsSyncing)? = nil,
             device: String? = nil, statePath: String = ":memory:",
             wire: Int = LibraryLogClient.wireVersion) throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys,
                                      wireVersion: wire)
        return try LibraryLog(store: store, episodes: episodes, settings: settings, client: client, keys: keys,
                              device: device ?? self.device, statePath: statePath)
    }

    /// Another device's write, straight into den-edge.
    func inject(_ sealed: (k: String, v: String), into edge: FakeLibraryEdge) {
        edge.state.withLock { state in
            state.missing = false
            state.head += 1
            state.rows[sealed.k] = LibraryLogClient.Entry(k: sealed.k, seq: state.head, v: sealed.v)
        }
    }

    func title(_ id: Int, type: String = "movie", format: Int = 4,
               extra: [String: JSONValue] = [:]) throws -> LibraryDocument {
        var body: [String: JSONValue] = [
            "format": .number(Double(format)), "kind": .string("title"),
            "title": .object(["type": .string(type), "id": .number(Double(id))]),
            "status": .object(["value": .string("watchlist"),
                               "at": .array([.number(1_789_000_000_000), .number(0), .string("web0000000000001")])]),
        ]
        body.merge(extra) { _, new in new }
        return try LibraryDocument(body: body)
    }

    /// A current-format library with SIMKL account 42 and its delivery cursor.
    func currentLibrary(_ edge: FakeLibraryEdge, store: any LibraryStore,
                        episodes: FakeEpisodes? = nil) async throws -> LibraryLog {
        edge.state.withLock { $0.wireMinimum = LibraryDocument.format }
        let tv = try log(edge, store: store, episodes: episodes)
        await tv.sync()
        let stamp = WireStamp(t: 1_000, c: 0, d: device)
        let connection = #"{"access_token":"token"}"#
        let since = String(decoding: try JSONEncoder().encode(stamp), as: UTF8.self)
        #expect(try await tv.writeV3Exact(.settings(SettingsRow(schema: 2, name: "trackers", values: [
            "simkl:42": WireStamped(.string(connection), at: stamp),
        ])), basedOn: 0))
        #expect(try await tv.writeV3Exact(.settings(SettingsRow(schema: 2, name: "deliver:simkl:42", values: [
            "since": WireStamped(.string(since), at: stamp),
            "lease": WireStamped(.stringArray([device, "2"]), at: stamp),
        ])), basedOn: 0))
        #expect(await tv.wireMinimum == LibraryDocument.format)
        return tv
    }

    /// Deliver from a current-format fixture. It has not crossed a generation boundary, so no restore wait applies.
    func deliverAfterNewStore(_ tv: LibraryLog, _ tracker: V4Tracker, at seconds: Double) async -> Bool {
        return await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device,
                                  now: at(seconds))
    }
}

/// SIMKL as delivery sees it: a fixed snapshot, a count of every request, and a hook on each watched request.
final class V4Tracker: WatchTracker, @unchecked Sendable {
    let id = TrackerID.simkl
    struct Sent { var watched = 0; var unwatched = 0; var listed = 0; var rated = 0 }
    let sent = Mutex(Sent())
    /// List requests fail while set, as an outage would.
    let listFails = Mutex(false)
    private let snapshot: TrackerJournalSnapshot
    private let onWatched: @Sendable () -> Void

    init(watched: [WatchedMark] = [], watchlist: [WatchlistEntry] = [],
         onWatched: @escaping @Sendable () -> Void = {}) {
        snapshot = TrackerJournalSnapshot(watched: watched, watchlist: watchlist, ratings: [], episodesComplete: true)
        self.onWatched = onWatched
    }

    func journalSnapshot() async throws -> TrackerJournalSnapshot { snapshot }
    func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
    func pushWatched(_ marks: [WatchedMark]) async -> Bool {
        sent.withLock { $0.watched += marks.count }
        onWatched()
        return true
    }
    func pushUnwatched(_ items: [TrackedItem]) async -> Bool { sent.withLock { $0.unwatched += items.count }; return true }
    func pushList(_ changes: [ListChange]) async -> Bool {
        guard !listFails.withLock({ $0 }) else { return false }
        sent.withLock { $0.listed += changes.count }
        return true
    }
    func pushRatings(_ changes: [RatingChange]) async -> Bool { sent.withLock { $0.rated += changes.count }; return true }
}

extension LibraryLog {
    /// Sets the list removals sent, as a delivery pass would record them.
    func setRemovalsSent(_ sent: [String: [Date]]) { removalsSent = sent }

    /// The state-table entries under `prefix`, and putting them back: a crash between two writes, replayed.
    func stateEntries(_ prefix: String) -> [(key: String, value: Data)] {
        table.all().filter { $0.key.hasPrefix(prefix) }.map { (key: $0.key, value: $0.value) }
    }

    func putState(_ entries: [(key: String, value: Data)]) throws { try table.apply(put: entries) }
}
