import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// Another device's edits, read from the log, as tracker writes — and never a removal (Den Web epic §C).
@Suite("Tracker intents from the library log")
struct TrackerIntentTests {
    private let dune = MediaIdentifier(693134, .movie)
    private let severance = MediaIdentifier(95396, .tv)
    private let since = Date(timeIntervalSince1970: 1_789_000_000)
    private func at(_ seconds: Double) -> Date { since.addingTimeInterval(seconds) }

    private func row(_ record: LibraryRecord, by device: String = "web1") -> WireRow {
        .title(TitleRow(record: record, device: device, known: nil, extras: nil))
    }

    private func intents(_ after: WireRow, over before: WireRow? = nil) -> [TrackerIntent] {
        TrackerIntent.from(before: before, after: after, localDevices: ["tv1"], since: since)
    }

    @Test("a watchlist add, a watched movie and a reaction from the web become tracker writes")
    func test_webEdits() {
        let listed = LibraryStateMachine.addToWatchlist(LibraryRecord(id: dune, addedAt: at(5), at: at(5)), at: at(10))
        #expect(intents(row(listed)) == [.listed(dune, at: at(10))])

        let watched = LibraryStateMachine.markWatched(listed, at: at(20))
        #expect(intents(row(watched), over: row(listed)) == [.watched(dune, season: nil, episode: nil, at: at(20))])

        let loved = LibraryStateMachine.react(watched, .love, at: at(30))
        #expect(intents(row(loved), over: row(watched)) == [.reacted(dune, .love, at: at(30))])
    }

    @Test("nothing for a row already seen, this TV's own edit, an edit from before, or a series marked watched")
    func test_nothingToSend() {
        let listed = LibraryStateMachine.addToWatchlist(LibraryRecord(id: dune, addedAt: at(5), at: at(5)), at: at(10))
        #expect(intents(row(listed), over: row(listed)).isEmpty)
        #expect(intents(row(listed, by: "tv1")).isEmpty)
        let old = LibraryStateMachine.addToWatchlist(LibraryRecord(id: dune, addedAt: at(-50), at: at(-50)), at: at(-40))
        #expect(intents(row(old)).isEmpty)
        let series = LibraryStateMachine.markWatched(LibraryRecord(id: severance, addedAt: at(5), at: at(5)), at: at(10))
        #expect(intents(row(series)).isEmpty, "a series goes as its episodes")
    }

    @Test("a pre-migration local device alias is not replayed to trackers")
    func test_localAliasIsNotRemote() {
        let listed = LibraryStateMachine.addToWatchlist(
            LibraryRecord(id: dune, addedAt: at(5), at: at(5)), at: at(10))
        let legacyUUID = "550e8400-e29b-41d4-a716-446655440000"
        #expect(TrackerIntent.from(before: nil, after: row(listed, by: legacyUUID),
                                  localDevices: ["0011223344556677", legacyUUID], since: since).isEmpty)
    }

    @Test("the old ambiguous local episode stamp is not replayed to trackers")
    func test_legacyLocalStampIsNotRemote() async throws {
        let edge = FakeLibraryEdge()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 8, count: 32)))
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let listed = LibraryStateMachine.addToWatchlist(
            LibraryRecord(id: dune, addedAt: at(5), at: at(5)), at: at(10))
        try await LibraryLog(store: InMemoryLibraryStore([listed]), client: client, keys: keys,
                             device: "local", statePath: ":memory:").sync()

        final class Sent: @unchecked Sendable { var intents: [TrackerIntent] = [] }
        let sent = Sent()
        let feed = LibraryLog.TrackerFeed(since: since) { sent.intents += $0 }
        try await LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys,
                             device: "0011223344556677", statePath: ":memory:", trackerFeed: feed).sync()

        #expect(sent.intents.isEmpty)
    }

    @Test("a removal or a cleared reaction never reaches a tracker")
    func test_neverDestructive() {
        let listed = LibraryStateMachine.addToWatchlist(LibraryRecord(id: dune, addedAt: at(5), at: at(5)), at: at(10))
        var removed = listed
        removed.isDeleted = Stamped(true, at: at(20))
        #expect(intents(row(removed), over: row(listed)).isEmpty)
        let loved = LibraryStateMachine.react(listed, .love, at: at(20))
        let cleared = LibraryStateMachine.react(loved, nil, at: at(30))
        #expect(intents(row(cleared), over: row(loved)).isEmpty)
    }

    @Test("an episode marked Seen on the web goes with its coordinates, once")
    func test_episode() throws {
        let t = Int64(at(10).timeIntervalSince1970 * 1000)
        let json = #"{"kind":"ep","schema":2,"title":{"type":"tv","id":95396},"season":1,"episode":2,"#
            + #""progress":{"value":1,"at":[\#(t),0,"web1"],"viewing":0,"seconds":3000}}"#
        let seen = try JSONDecoder().decode(WireRow.self, from: Data(json.utf8))
        #expect(intents(seen) == [.watched(severance, season: 1, episode: 2, at: at(10))])
        #expect(intents(seen, over: seen).isEmpty)
    }

    @Test("a TV pulling the web's edit hands it to the feed")
    func test_pullFeedsTrackers() async throws {
        let edge = FakeLibraryEdge()
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        let listed = LibraryStateMachine.addToWatchlist(LibraryRecord(id: dune, addedAt: at(5), at: at(5)), at: at(10))
        try await LibraryLog(store: InMemoryLibraryStore([listed]), client: client, keys: keys,
                             device: "aaaaaaaaaaaaaaaa",
                             statePath: ":memory:").sync()

        final class Sent: @unchecked Sendable { var intents: [TrackerIntent] = [] }
        let sent = Sent()
        let feed = LibraryLog.TrackerFeed(since: since) { sent.intents += $0 }
        try await LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys,
                             device: "bbbbbbbbbbbbbbbb",
                             statePath: ":memory:", trackerFeed: feed).sync()
        #expect(sent.intents == [.listed(dune, at: at(10))])
    }
}
