import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// The TV's library sync arrives at exactly what it did before its documents were held in den-core
/// (`HeldDocuments`): the documents it writes to den-edge on a first sync and after edits, what a pull applies to the
/// local library and episode store, and what a tracker delivery pass sends and settles. Each digest was recorded from
/// the path that decoded every den-core answer in Swift, on the same fixture.
@Suite("Library sync parity with den-core holding the documents", .serialized)
struct LibraryColumnsParityTests: LibraryV4Testing {
    private static let web = "0123456789abcdef"

    /// Every row den-edge holds, opened: a document as den-core decodes it, any other row as its JSON, by name.
    private func edgeDump(_ edge: FakeLibraryEdge) throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try edge.state.withLock { $0.rows.values.map { $0 } }.map { entry -> String in
            let plaintext = try LibraryWire.open(k: entry.k, v: entry.v, keys: keys)
            if plaintext.first == UInt8(ascii: "{") {
                let row = try JSONValue.parse(plaintext)
                return String(decoding: try encoder.encode(row), as: UTF8.self)
            }
            let decoded = try SyncCore.docDecode(plaintext)
            return "\(decoded.name ?? "?") " + String(decoding: try encoder.encode(decoded.document), as: UTF8.self)
        }.sorted()
    }

    private func local(_ store: InMemoryLibraryStore, _ episodes: FakeEpisodes) async -> [String] {
        let records = await store.allIncludingTombstones().map { record in
            let row = TitleRow(record: record, device: device, known: nil)
            return "\(row.title.type):\(row.title.id) \(row.status) \(row.resume) \(row.reaction) \(row.deleted) "
                + "\(row.addedAt) \(row.watchedAt ?? -1)"
        }
        let states = await episodes.episodeStates().map {
            "\($0.series) \($0.season)x\($0.episode) \($0.progress ?? -1) \($0.progressAt?.timeIntervalSince1970 ?? -1) "
                + "\($0.seconds ?? -1) \($0.playing.map(String.init) ?? "-") "
                + "\($0.unwatchedAt?.timeIntervalSince1970 ?? -1)"
        }
        let extras = await episodes.titleExtras().map {
            "\($0.key) \($0.value.dismissedAt?.timeIntervalSince1970 ?? -1) "
                + "\($0.value.episodesResetAt?.timeIntervalSince1970 ?? -1)"
        }
        return records.sorted() + states.sorted() + extras.sorted()
    }

    private static func digest(_ lines: [String]) -> String {
        if ProcessInfo.processInfo.environment["DEN_PARITY_DUMP"] == "1" { print(lines.joined(separator: "\n")) }
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }
            .joined().prefix(16).description
    }

    private func check(_ value: String, _ expected: String, _ label: String,
                       sourceLocation: SourceLocation = #_sourceLocation) {
        print("parity: \(label): \(value)")
        #expect(value == expected, "\(label)", sourceLocation: sourceLocation)
    }

    /// Six series (two seasons of four) and six films, in every state the TV writes.
    private func fixture(_ store: InMemoryLibraryStore, _ episodes: FakeEpisodes) async throws {
        try await series(store, episodes)
        try await films(store)
    }

    private func series(_ store: InMemoryLibraryStore, _ episodes: FakeEpisodes) async throws {
        for n in 0..<6 {
            let series = MediaIdentifier(5000 + n, .tv)
            try await store.upsert(LibraryStateMachine.addToWatchlist(
                LibraryRecord(id: series, addedAt: at(0), title: "Series \(n)", at: at(0)), at: at(Double(n))))
            for season in 1...2 {
                for episode in 1...4 {
                    let t = at(Double(1_000 + n * 100 + season * 10 + episode))
                    switch (n + season + episode) % 4 {
                    case 0: await episodes.set(EpisodeState(series: series, season: season, episode: episode,
                                                            progress: 1, progressAt: t))
                    case 1: await episodes.set(EpisodeState(series: series, season: season, episode: episode,
                                                            progress: 0.4, progressAt: t, seconds: 900, playing: false))
                    case 2: await episodes.set(EpisodeState(series: series, season: season, episode: episode,
                                                            progress: 1, progressAt: t,
                                                            unwatchedAt: t.addingTimeInterval(5)))
                    default: break
                    }
                }
            }
        }
        await episodes.set(TitleExtras(episodesResetAt: at(900)), for: MediaIdentifier(5003, .tv))
        await episodes.set(TitleExtras(dismissedAt: at(950)), for: MediaIdentifier(5004, .tv))
    }

    private func films(_ store: InMemoryLibraryStore) async throws {
        for n in 0..<6 {
            let base = LibraryRecord(id: MediaIdentifier(1000 + n, .movie), addedAt: at(0), title: "Film \(n)", at: at(0))
            let t = at(Double(2_000 + n * 10))
            let record: LibraryRecord
            switch n {
            case 0: record = LibraryStateMachine.markWatched(base, at: t)
            case 1:
                var removed = base
                removed.isDeleted = Stamped(true, at: t.addingTimeInterval(-5))
                record = LibraryStateMachine.updateProgress(removed, to: 0.3, at: t)
            case 2: record = LibraryStateMachine.addToWatchlist(base, at: t)
            case 3: record = LibraryStateMachine.react(LibraryStateMachine.markWatched(base, at: t), .love, at: t + 1)
            case 4: record = LibraryStateMachine.remove(LibraryStateMachine.addToWatchlist(base, at: t), at: t + 2)
            default: record = LibraryStateMachine.unwatch(LibraryStateMachine.markWatched(base, at: t), at: t + 3)
            }
            try await store.upsert(record)
        }
    }

    private func webStamp(_ seconds: Double) -> JSONValue {
        .array([.number((1_789_000_000 + seconds) * 1000), .number(0), .string(Self.web)])
    }

    @Test("first sync, edits, another device's writes, a fresh log and a delivery pass")
    func test_parity() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let store = InMemoryLibraryStore()
        let episodes = FakeEpisodes()
        try await fixture(store, episodes)
        let tv = try log(edge, store: store, episodes: episodes)
        await tv.sync()
        check(Self.digest(try edgeDump(edge)), "d222a1fa1985a63d", "first sync")

        // This TV's edits: a film un-watched, an episode part-way, a reaction, a series reset.
        let film = try #require(await store.item(MediaIdentifier(1000, .movie)))
        try await store.upsert(LibraryStateMachine.unwatch(film, at: at(5_000)))
        let reacted = try #require(await store.item(MediaIdentifier(1002, .movie)))
        try await store.upsert(LibraryStateMachine.react(reacted, .dislike, at: at(5_010)))
        await episodes.set(EpisodeState(series: MediaIdentifier(5001, .tv), season: 2, episode: 3, progress: 0.7,
                                        progressAt: at(5_020), seconds: 1_500, playing: true))
        await episodes.set(TitleExtras(episodesResetAt: at(5_030)), for: MediaIdentifier(5005, .tv))
        await tv.sync()
        check(Self.digest(try edgeDump(edge)), "db2d3cce80c32a7f", "after this TV's edits")

        try anotherDeviceWrites(into: edge)
        await tv.sync()
        check(Self.digest(await local(store, episodes)), "e1a6aa08d1908e8a", "the local state after another device's writes")
        check(Self.digest(try edgeDump(edge)), "dd05a56e6b43a064", "den-edge after merging them")

        // A fresh log on an empty TV reads all of it.
        let (freshStore, freshEpisodes) = (InMemoryLibraryStore(), FakeEpisodes())
        let fresh = try log(edge, store: freshStore, episodes: freshEpisodes, device: "bbbbbbbbbbbbbbbb")
        await fresh.sync()
        check(Self.digest(await local(freshStore, freshEpisodes)), "c5f3226e39abd90e", "a fresh log's full pass")
        check(Self.digest(try edgeDump(edge)), "dd05a56e6b43a064", "den-edge after the fresh log's sync")

        try await deliveryPass(tv, edge)
    }

    /// Another device: a reaction on a film, and a play of an episode.
    private func anotherDeviceWrites(into edge: FakeLibraryEdge) throws {
        let title = try title(1001, extra: ["reaction": .object(["value": .string("like"), "at": webStamp(6_000)])])
        inject(try LibraryWire.seal(.document(title), keys: keys, write: true), into: edge)
        let season = try LibraryDocument(body: [
            "format": .number(4), "kind": .string("season"), "season": .number(1), "seasonReset": .null,
            "title": .object(["type": .string("tv"), "id": .number(5002)]),
            "episodes": .object(["4": .object(["progress": .object(["value": .number(1), "at": webStamp(6_010),
                                                                     "viewing": .number(0)]),
                                               "imported": .bool(false), "plays": .object(["0": .number(1_789_006_010_000)]),
                                               "cleared": .null])]),
        ])
        inject(try LibraryWire.seal(.document(season), keys: keys, write: true), into: edge)
    }

    /// A delivery pass for SIMKL account 42 over every document.
    private func deliveryPass(_ tv: LibraryLog, _ edge: FakeLibraryEdge) async throws {
        let stamp = WireStamp(t: 1_000, c: 0, d: device)
        let since = String(decoding: try JSONEncoder().encode(stamp), as: UTF8.self)
        #expect(try await tv.writeV3Exact(.settings(SettingsRow(schema: 2, name: "trackers", values: [
            "simkl:42": WireStamped(.string(#"{"access_token":"token"}"#), at: stamp),
        ])), basedOn: 0))
        #expect(try await tv.writeV3Exact(.settings(SettingsRow(schema: 2, name: "deliver:simkl:42", values: [
            "since": WireStamped(.string(since), at: stamp),
            "lease": WireStamped(.stringArray([device, "2"]), at: stamp),
        ])), basedOn: 0))
        let tracker = V4Tracker()
        let delivered = await deliverAfterNewStore(tv, tracker, at: 2_000_000)
        let sent = tracker.sent.withLock { "\($0.watched) \($0.unwatched) \($0.listed) \($0.rated)" }
        let held = await tv.heldRemovals(provider: "simkl", account: "42", now: at(2_000_000))
        check("\(delivered) \(sent)", "true 12 0 7 12", "the pass, and what it sent: watched, unwatched, listed, rated")
        check("\(held.titles) \(held.approval.map { "\($0)" } ?? "-")", "[] -", "the held removals")
        check(Self.digest(try edgeDump(edge)), "1a61dc1b80120289", "den-edge after the pass")
    }
}
