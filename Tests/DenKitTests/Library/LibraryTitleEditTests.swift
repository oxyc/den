import Foundation
import Testing
@testable import DenKit

/// A title field this TV edits on a title whose document den-edge already holds — the watchlist, a removal, a
/// reaction — stays edited through the TV's sync loop (push, pull, another round, a relaunch), is what den-edge's
/// document holds, and is what a second device reads.
@Suite("A title edit over a document den-edge holds survives the sync loop", .serialized)
struct LibraryTitleEditTests: LibraryV4Testing {
    private static let web = "0123456789abcdef"

    private func webStamp(_ date: Date) -> JSONValue {
        .array([.number(Double(TitleRow.milliseconds(date))), .number(0), .string(Self.web)])
    }

    /// den-edge's document `name`, as den-core decodes it.
    private func edgeBody(_ edge: FakeLibraryEdge, _ name: String) throws -> [String: JSONValue]? {
        let k = LibraryWire.hex(LibraryWire.rowMac(name, keys: keys))
        guard let entry = edge.state.withLock({ $0.rows[k] }) else { return nil }
        let plaintext = try LibraryWire.open(k: entry.k, v: entry.v, keys: keys)
        guard case .object(let body)? = try SyncCore.docDecode(plaintext).document else { return nil }
        return body
    }

    /// den-edge's document for `id`, as den-core decodes it.
    private func edgeDocument(_ edge: FakeLibraryEdge, _ id: MediaIdentifier) throws -> TitleRow? {
        guard let body = try edgeBody(edge, "title:\(id.mediaType.rawValue):\(id.id.rawValue)") else { return nil }
        return try LibraryDocument(body: body).titleRow
    }

    /// One edit, checked on this TV, on den-edge and on a second device after every step of the sync loop.
    private func check(_ id: MediaIdentifier, existing: [String: JSONValue],
                       edit: (LibraryRecord, Date) -> LibraryRecord,
                       holds: @escaping (LibraryRecord?) -> Bool, onEdge: (TitleRow?) -> Bool,
                       sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("title-edit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let statePath = directory.appendingPathComponent("state.sqlite").path

        let edge = FakeLibraryEdge()
        edge.state.withLock { $0.wireMinimum = LibraryDocument.format }
        let document = try title(id.id.rawValue, type: id.mediaType.rawValue, extra: existing)
        inject(try LibraryWire.seal(.document(document), keys: keys, write: true), into: edge)

        let store = InMemoryLibraryStore()
        let episodes = FakeEpisodes()
        var tv = try log(edge, store: store, episodes: episodes, statePath: statePath)
        await tv.sync()

        let now = Date()
        let before = await store.item(id) ?? LibraryRecord(id: id, addedAt: now, at: .distantPast)
        try await store.upsert(edit(before, now))
        #expect(holds(await store.item(id)), "the edit, before any sync", sourceLocation: sourceLocation)

        for step in ["first sync", "second sync", "third sync"] {
            await tv.sync()
            #expect(holds(await store.item(id)), "this TV after its \(step)", sourceLocation: sourceLocation)
            #expect(onEdge(try edgeDocument(edge, id)), "den-edge after the \(step)", sourceLocation: sourceLocation)
        }

        // The TV relaunches: the same library store, its log read back from the state file.
        tv = try log(edge, store: store, episodes: episodes, statePath: statePath)
        await tv.sync()
        await tv.sync()
        #expect(holds(await store.item(id)), "this TV after a relaunch", sourceLocation: sourceLocation)
        #expect(onEdge(try edgeDocument(edge, id)), "den-edge after a relaunch", sourceLocation: sourceLocation)

        let otherStore = InMemoryLibraryStore()
        let other = try log(edge, store: otherStore, episodes: FakeEpisodes(), device: "bbbbbbbbbbbbbbbb")
        await other.sync()
        #expect(holds(await otherStore.item(id)), "a second device", sourceLocation: sourceLocation)
    }

    private static func watchlisted(_ record: LibraryRecord?) -> Bool {
        record.map { $0.isActive && $0.status.value == .watchlist } ?? false
    }

    @Test("a series added to the watchlist")
    func seriesAddedToWatchlist() async throws {
        let seen = Date().addingTimeInterval(-86_400 * 30)
        try await check(MediaIdentifier(84773, .tv), existing: [
            "status": .object(["value": .string("none"), "at": webStamp(seen)]),
        ], edit: LibraryStateMachine.addToWatchlist, holds: Self.watchlisted,
           onEdge: { $0?.status.value == .watchlist && $0?.deleted.value == false })
    }

    @Test("a removed series added to the watchlist again")
    func removedSeriesAddedAgain() async throws {
        let seen = Date().addingTimeInterval(-86_400 * 30)
        try await check(MediaIdentifier(84773, .tv), existing: [
            "status": .object(["value": .string("watchlist"), "at": webStamp(seen)]),
            "deleted": .object(["value": .bool(true), "at": webStamp(seen.addingTimeInterval(60))]),
        ], edit: LibraryStateMachine.addToWatchlist, holds: Self.watchlisted,
           onEdge: { $0?.status.value == .watchlist && $0?.deleted.value == false })
    }

    @Test("a film added to the watchlist")
    func filmAddedToWatchlist() async throws {
        let seen = Date().addingTimeInterval(-86_400 * 30)
        try await check(MediaIdentifier(120, .movie), existing: [
            "status": .object(["value": .string("none"), "at": webStamp(seen)]),
        ], edit: LibraryStateMachine.addToWatchlist, holds: Self.watchlisted,
           onEdge: { $0?.status.value == .watchlist && $0?.deleted.value == false })
    }

    @Test("a series removed from the watchlist")
    func seriesRemoved() async throws {
        let seen = Date().addingTimeInterval(-86_400 * 30)
        try await check(MediaIdentifier(84773, .tv), existing: [
            "status": .object(["value": .string("watchlist"), "at": webStamp(seen)]),
        ], edit: LibraryStateMachine.remove, holds: { $0?.isActive == true && $0?.status.value == WatchStatus.none },
           onEdge: { $0?.status.value == WatchStatus.none && $0?.deleted.value == false })
    }

    /// Parity with Den Web: den-edge's `libraryV4.test.ts` takes the same series off the watchlist at the same moment
    /// ("a series taken off the watchlist ends with the document fields the TV writes") and checks the same fields.
    @Test("a series taken off the watchlist ends with the document fields Den Web writes")
    func seriesRemovedAsOnTheWeb() async throws {
        let listed = 1_789_000_000_000.0, removed = 1_789_000_600_000.0
        func stamp(_ t: Double) -> JSONValue { .array([.number(t), .number(0), .string("web0000000000001")]) }
        func episode(_ t: Double) -> JSONValue {
            .object(["progress": .object(["value": .number(1), "at": stamp(t), "viewing": .number(0)]),
                     "imported": .bool(false), "plays": .object(["0": .number(t)]), "cleared": .null])
        }
        let season: [String: JSONValue] = [
            "format": .number(4), "kind": .string("season"), "season": .number(1), "seasonReset": .null,
            "title": .object(["type": .string("tv"), "id": .number(84773)]),
            "episodes": .object(["1": episode(listed + 100_000), "2": episode(listed + 101_000)]),
        ]
        let edge = FakeLibraryEdge()
        edge.state.withLock { $0.wireMinimum = LibraryDocument.format }
        let series = try title(84773, type: "tv", extra: ["status": .object(["value": .string("watchlist"),
                                                                            "at": stamp(listed)]),
                                                          "addedAt": .number(listed)])
        inject(try LibraryWire.seal(.document(series), keys: keys, write: true), into: edge)
        inject(try LibraryWire.seal(.document(try LibraryDocument(body: season)), keys: keys, write: true), into: edge)
        let store = InMemoryLibraryStore()
        let tv = try log(edge, store: store, episodes: FakeEpisodes())
        await tv.sync()
        let id = MediaIdentifier(84773, .tv)
        try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(id)),
                                                          at: Date(timeIntervalSince1970: removed / 1000)))
        await tv.sync()
        await tv.sync()

        let document = try #require(try edgeBody(edge, "title:tv:84773"))
        #expect(document["status"]?.object?["value"] == .string("none"))
        #expect(document["status"]?.object?["at"]?.array?.first == .number(removed))
        #expect(document["deleted"] == nil, "not tombstoned")
        #expect(try edgeBody(edge, "season:tv:84773:1") == season, "its episodes are kept as they were")
    }

    /// The film goes to `none` on this TV at once, and den-core's `watchlist_remove` puts it back to `watched` when the
    /// push applies it, since the film still shows its play: what was watched stays watched.
    @Test("a watched film removed from the watchlist goes back to watched, with its play")
    func watchedFilmRemoved() async throws {
        let seen = Date().addingTimeInterval(-86_400 * 30)
        let id = MediaIdentifier(120, .movie)
        let playedAt = Double(TitleRow.milliseconds(seen))
        let edge = FakeLibraryEdge()
        edge.state.withLock { $0.wireMinimum = LibraryDocument.format }
        let document = try title(120, type: "movie", extra: [
            "status": .object(["value": .string("watchlist"), "at": webStamp(seen.addingTimeInterval(60))]),
            "resume": .object(["value": .number(1), "at": webStamp(seen), "viewing": .number(0)]),
            "watch": .object(["imported": .bool(false), "plays": .object(["0": .number(playedAt)]), "cleared": .null]),
        ])
        inject(try LibraryWire.seal(.document(document), keys: keys, write: true), into: edge)
        let store = InMemoryLibraryStore()
        let tv = try log(edge, store: store, episodes: FakeEpisodes())
        await tv.sync()
        try await store.upsert(LibraryStateMachine.remove(try #require(await store.item(id)), at: Date()))
        await tv.sync()
        await tv.sync()
        #expect(try edgeDocument(edge, id)?.status.value == .watched)
        #expect(try edgeDocument(edge, id)?.deleted.value == false)
        #expect(await store.item(id)?.status.value == .watched)
        #expect(await store.item(id)?.isActive == true)
    }

    @Test("a reaction on a series")
    func seriesReaction() async throws {
        let seen = Date().addingTimeInterval(-86_400 * 30)
        try await check(MediaIdentifier(84773, .tv), existing: [
            "status": .object(["value": .string("watched"), "at": webStamp(seen)]),
        ], edit: { LibraryStateMachine.react($0, .love, at: $1) }, holds: { $0?.reaction.value == .love },
           onEdge: { $0?.reaction.value == .love })
    }

    @Test("a reaction on a film")
    func filmReaction() async throws {
        let seen = Date().addingTimeInterval(-86_400 * 30)
        try await check(MediaIdentifier(120, .movie), existing: [
            "status": .object(["value": .string("watched"), "at": webStamp(seen)]),
        ], edit: { LibraryStateMachine.react($0, .like, at: $1) }, holds: { $0?.reaction.value == .like },
           onEdge: { $0?.reaction.value == .like })
    }
}
