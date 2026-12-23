import Foundation
import Testing
@testable import DenKit

/// The TV's side of library v4 (den-spec wire/library-v4.md §3, §4, §12, §13): documents on the wire, the library
/// they live in, and the refusals that show "Library update required". Every rule is den-core's; these hold the client
/// to carrying it faithfully.
@Suite("Library v4 on the TV")
struct LibraryV4Tests: LibraryV4Testing {

    // MARK: Documents on the wire

    @Test("document names are den-core's doc_name")
    func namesMatchDenCore() throws {
        let season = try LibraryDocument(body: [
            "format": .number(4), "kind": .string("season"), "season": .number(2),
            "title": .object(["type": .string("tv"), "id": .number(1399)]),
            "seasonReset": .null, "episodes": .object([:]),
        ])
        let delivery = try LibraryDocument(body: [
            "format": .number(4), "kind": .string("delivery"), "provider": .string("simkl"),
            "account": .string("4812736"), "title": .object(["type": .string("tv"), "id": .number(1399)]),
            "season": .number(1), "entries": .object([:]),
        ])
        for document in [try title(550), season, delivery] {
            #expect(document.name == (try SyncCore.docName(document.json)))
        }
        #expect(season.name == "season:tv:1399:2")
        #expect(delivery.name == "dlv:simkl:4812736:tv:1399:1")
    }

    @Test("a document seals compressed and opens back; framing, identity and kinds are told apart")
    func documentFraming() throws {
        let document = try title(550)
        let sealed = try LibraryWire.seal(.document(document), keys: keys, write: true)
        #expect(try LibraryWire.open(k: sealed.k, v: sealed.v, keys: keys).first == 0x00, "§4: 0x00 + DEFLATE")
        #expect(LibraryWire.openEntry(k: sealed.k, v: sealed.v, keys: keys) == .row(.document(document)))

        // Sealed under another title's name: it opens, but its identity doesn't HMAC to its key.
        let plaintext = try #require(try SyncCore.docEncode(document.json, write: false))
        let other = try LibraryWire.seal(plaintext, name: "title:movie:551", keys: keys)
        #expect(LibraryWire.openEntry(k: other.k, v: other.v, keys: keys) == .unreadable("identity"))

        let newer = try LibraryWire.seal(Data([0x01, 0x02]), name: "title:movie:552", keys: keys)
        #expect(LibraryWire.openEntry(k: newer.k, v: newer.v, keys: keys) == .newer("framing"))

        let unknown = try LibraryWire.seal(Data(#"{"kind":"zzz","v":1}"#.utf8), name: "zzz:1", keys: keys)
        #expect(LibraryWire.openEntry(k: unknown.k, v: unknown.v, keys: keys) == .other("zzz"))
    }

    @Test("JSON parsed whole is the JSON decoded value by value")
    func parseMatchesDecode() throws {
        let text = #"""
        {"format":4,"kind":"season","title":{"type":"tv","id":95396},"season":1,"seasonReset":null,
         "episodes":{"3":{"progress":{"value":0.4,"at":[1789000000123,2,"aaaaaaaaaaaaaaaa"],"viewing":0,"seconds":900.5},
         "plays":{"0":1789000000000,"-1":0},"imported":true,"cleared":[1,[0,0,""]]}},
         "flags":[true,false,0,1,-1,1e-7,12345678901234567,0.95,"é\u0000\"",[],{}],"unknown":{"nested":[[null]]}}
        """#
        let data = Data(text.utf8)
        #expect(try JSONValue.parse(data) == JSONDecoder().decode(JSONValue.self, from: data))
        for fragment in ["true", "0", "1.5", "\"x\"", "null", "[]"] {
            let data = Data(fragment.utf8)
            #expect(try JSONValue.parse(data) == JSONDecoder().decode(JSONValue.self, from: data), "\(fragment)")
        }
    }

    /// `serialized` stands in for `JSONEncoder` where a value is written only to be decoded as a typed row
    /// (`LibraryDocument.titleRow`): every value, integral stamps and fractions included, must read back the same.
    @Test("JSON serialized whole reads back as the JSON encoded value by value")
    func serializedMatchesEncode() throws {
        let text = #"""
        {"kind":"rec","schema":2,"title":{"type":"movie","id":603},"addedAt":1789000000123,"watchedAt":null,
         "status":{"value":"watched","at":[1789000000123,2,"aaaaaaaaaaaaaaaa"]},"deleted":{"value":false,"at":[0,0,""]},
         "resume":{"value":0.4,"viewing":3,"seconds":900.5,"playing":true,"at":[1789000000124,0,"b"]},
         "flags":[true,false,0,1,-1,1e-7,12345678901234567,0.95,"é\u0000\"",[],{}],"unknown":{"nested":[[null]]}}
        """#
        let value = try JSONValue.parse(Data(text.utf8))
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
        #expect(try JSONDecoder().decode(JSONValue.self, from: value.serialized()) == encoded)
        let row = try LibraryDocument(body: ["format": .number(4), "kind": .string("title"),
                                             "title": .object(["type": .string("movie"), "id": .number(603)]),
                                             "status": value.object?["status"] ?? .null,
                                             "resume": value.object?["resume"] ?? .null,
                                             "addedAt": .number(1_789_000_000_123)]).titleRow
        #expect(row?.status.at == WireStamp(t: 1_789_000_000_123, c: 2, d: "aaaaaaaaaaaaaaaa"))
        #expect(row?.resume.value == 0.4 && row?.resume.seconds == 900.5 && row?.resume.playing == true)
        #expect(throws: EncodingError.self) { try JSONValue.number(.nan).serialized() }
    }

    @Test("a document over the write cap is refused before it is sent")
    func writeCapRefuses() throws {
        // Incompressible padding past 224 KiB sealed, in a member this build doesn't know.
        var generator = SplitMix64(seed: 4)
        let noise = (0..<300_000).map { _ in Character(UnicodeScalar(UInt8.random(in: 33...126, using: &generator))) }
        let document = try title(550, extra: ["padding": .string(String(noise))])
        #expect(throws: LibraryWire.WireError.tooLarge("title:movie:550")) {
            _ = try LibraryWire.seal(.document(document), keys: keys, write: true)
        }
    }

    @Test("rewrite staging takes den-edge's 2 MiB body, so a near-cap document stages")
    func stagingCap() throws {
        #expect(LibraryLogClient.maxRewriteBodyBytes == 2 * 1024 * 1024)
        let nearCap = LibraryLogClient.Write(k: "k", base: 0, v: String(repeating: "x", count: 256 * 1024))
        let batches = try LibraryLogClient.rewriteBatches(Array(repeating: nearCap, count: 9))
        #expect(batches.count == 2, "seven 256 KiB values fit one 2 MiB request, the rest the next")
        #expect(batches.flatMap { $0 }.count == 9)
    }

    // MARK: A library in v4

    @Test("relaunched, remote plays come back from the remembered documents as the pull read them")
    func remotePlaysFromRememberedDocuments() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let now = Date()
        let film = LibraryStateMachine.updateProgress(LibraryRecord(id: dune, addedAt: now, title: "Dune", at: now),
                                                      to: 0.4, at: now.addingTimeInterval(-10))
        try await log(edge, store: InMemoryLibraryStore([film]), device: "bbbbbbbbbbbbbbbb").sync()
        let episodes = FakeEpisodes()
        await episodes.set(EpisodeState(series: severance, season: 1, episode: 3, progress: 0.4, progressAt: now,
                                        seconds: 900))
        await episodes.set(EpisodeState(series: severance, season: 1, episode: 2, progress: 1,
                                        progressAt: now.addingTimeInterval(-60)))
        await episodes.set(EpisodeState(series: MediaIdentifier(1399, .tv), season: 2, episode: 1, progress: 1,
                                        progressAt: now.addingTimeInterval(-30)))
        try await log(edge, episodes: episodes, device: "cccccccccccccccc").sync()

        try await withLibraryLogFixture(prefix: "library-v4-plays") { fixture in
            let reader = try fixture.log { try log(edge, statePath: $0) }
            await reader.sync()
            let pulled = await reader.remotePlaySnapshot()
            #expect(pulled.exactControlPlays(now: now).count == 2,
                    "the film on one device, the episode on the other")
            let episode = pulled.exactControlPlays(now: now).first { $0.identifier == severance }
            #expect(episode?.fraction == 0.4)
            #expect(episode?.seconds == 900)

            let tally = SyncCoreTally()
            let relaunched = try fixture.log { try log(edge, statePath: $0) }
            let restored = await SyncCoreTally.$current.withValue(tally) {
                await relaunched.remotePlaySnapshot()
            }
            #expect(restored == pulled)
            #expect(tally.byOp == ["season_state_v4": 1],
                    "only the season with an episode part-way through is projected")
        }
    }

    /// A pause is written with the producer's state, not left to be inferred: a reader that sees one paused position
    /// (a phone launched by a Live Activity press) otherwise calls it playing, as it did on 2026-11-01.
    @Test("a paused film and episode reach another device as paused")
    func pausedPositionsCarryTheirState() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let now = Date()
        var film = LibraryStateMachine.updateProgress(LibraryRecord(id: dune, addedAt: now, title: "Dune", at: now),
                                                      to: 0.4, at: now.addingTimeInterval(-10))
        film.timeSeconds = 2400
        film.playing = false
        let episodes = FakeEpisodes()
        await episodes.set(EpisodeState(series: severance, season: 1, episode: 3, progress: 0.4, progressAt: now,
                                        seconds: 900, playing: false))
        try await log(edge, store: InMemoryLibraryStore([film]), device: "bbbbbbbbbbbbbbbb").sync()
        try await log(edge, episodes: episodes, device: "cccccccccccccccc").sync()

        try await withLibraryLogFixture(prefix: "library-v4-paused") { fixture in
            let reader = try fixture.log { try log(edge, statePath: $0) }
            await reader.sync()
            let plays = await reader.remotePlaySnapshot().exactControlPlays(now: now)
            #expect(plays.count == 2)
            for play in plays { #expect(!play.moving, "\(String(describing: play.identifier)) read as playing") }
        }
    }

    @Test("a new library starts at v4: its first batch names minimum 4 and it holds documents")
    func newLibraryIsV4() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let episodes = FakeEpisodes()
        await episodes.set(EpisodeState(series: severance, season: 1, episode: 3, progress: 0.4,
                                        progressAt: at(5), seconds: 900))
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1))])
        let tv = try log(edge, store: store, episodes: episodes)
        await tv.sync()

        #expect(await tv.wireMinimum == 4)
        #expect(edge.state.withLock(\.firstBatchMinimum) == "4")
        #expect(edge.state.withLock(\.wireMinimum) == 4)
        let names = Set(await tv.known.values.compactMap { $0.row.document?.name })
        #expect(names.isSuperset(of: ["title:movie:693134", "season:tv:95396:1"]))
        #expect(await !tv.known.values.contains { $0.row.isLegacy })
        #expect(await tv.format == LibraryFormat(version: 4))

        // A second TV reads the same library back into its own stores, and nothing echoes.
        let (otherStore, otherEpisodes) = (InMemoryLibraryStore(), FakeEpisodes())
        let other = try log(edge, store: otherStore, episodes: otherEpisodes, device: "bbbbbbbbbbbbbbbb")
        await other.sync()
        #expect(await otherStore.item(dune)?.status.value == .watchlist)
        let state = try #require(await otherEpisodes.states.first { $0.episode == 3 })
        #expect(state.progress == 0.4 && state.seconds == 900)
        let writes = edge.state.withLock(\.writes)
        await tv.sync()
        await other.sync()
        #expect(edge.state.withLock(\.writes) == writes, "documents read back write nothing")
    }

    @Test("a title document the web wrote keeps its fields, and the TV adds none it never set")
    func titleWritesKeepTheDocument() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let store = InMemoryLibraryStore()
        let tv = try log(edge, store: store)
        await tv.sync()
        // The web writes a reaction only, plus a field from a newer build.
        let reacted = try LibraryDocument(body: [
            "format": .number(4), "kind": .string("title"),
            "title": .object(["type": .string("movie"), "id": .number(550)]),
            "reaction": .object(["value": .string("love"),
                                 "at": .array([.number(1_789_000_100_000), .number(0), .string("web0")])]),
            "future": .string("kept"),
        ])
        let sealed = try LibraryWire.seal(.document(reacted), keys: keys, write: true)
        inject(sealed, into: edge)
        await tv.sync()
        let record = try #require(await store.item(MediaIdentifier(550, .movie)))
        #expect(record.reaction.value == .love)

        try await store.upsert(LibraryStateMachine.addToWatchlist(record, at: at(200)))
        await tv.sync()
        let stored = try #require(edge.state.withLock { $0.rows[sealed.k] })
        guard case .row(.document(let written)) = LibraryWire.openEntry(k: sealed.k, v: stored.v, keys: keys) else {
            Issue.record("the title document no longer opens"); return
        }
        #expect(written.body["future"] == .string("kept"))
        #expect(written.body["reaction"]?.object?["value"] == .string("love"))
        #expect(written.body["status"]?.object?["value"] == .string("watchlist"))
        #expect(written.body["episodesReset"] == nil && written.body["watchedAt"] == nil,
                "never set by anyone, so never written")
    }

    // MARK: Refusals (§4, §13)

    @Test("a library at a newer minimum answers 426 and shows Library update required; nothing is written")
    func newerMinimumNeedsUpdate() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 5)
        let tv = try log(edge, store: InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist,
                                                                          addedAt: at(0), at: at(1))]))
        await tv.sync()
        #expect(await tv.wireMinimum == 5)
        #expect(await tv.format.updateRequired)
        #expect(edge.state.withLock(\.writes) == 0)
    }

    @Test("a pre-v4 restore is left untouched and explains how to recover it")
    func preV4RestoreIsRefused() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 3)
        let old = TitleRow(record: LibraryRecord(id: dune, status: .watchlist,
                                                  addedAt: at(0), at: at(1)), device: device, known: nil)
        let sealed = try LibraryWire.seal(.title(old), keys: keys)
        edge.state.withLock { state in
            state.head = 1
            state.rows[sealed.k] = LibraryLogClient.Entry(k: sealed.k, seq: 1, v: sealed.v)
        }
        let local = InMemoryLibraryStore([LibraryRecord(id: severance, status: .watchlist,
                                                         addedAt: at(2), at: at(2))])
        let tv = try log(edge, store: local)

        await tv.sync()

        #expect(await tv.format.switchFailure == LibraryLog.preV4BackupError)
        #expect(await tv.known.isEmpty)
        #expect(edge.state.withLock(\.writes) == 0)
        #expect(edge.state.withLock { $0.rows[sealed.k]?.v } == sealed.v)
    }

    @Test("a profile-aware household instance reads a wire-5 minimum, but not one above the wire it speaks")
    func profileAwareInstanceReadsWireFive() async throws {
        let five = try log(FakeLibraryEdge(wireMinimum: 5), store: InMemoryLibraryStore(), wire: 5)
        await five.sync()
        #expect(await !five.format(instanceWire: 5).updateRequired)
        let six = try log(FakeLibraryEdge(wireMinimum: 6), store: InMemoryLibraryStore(), wire: 5)
        await six.sync()
        #expect(await six.wireMinimum == 6)
        #expect(await six.format(instanceWire: 5).updateRequired)
    }

    @Test("a document without a nameable identity is refused")
    func identityIsRequired() {
        let title: JSONValue = .object(["type": .string("tv"), "id": .number(1)])
        for body: [String: JSONValue] in [
            ["kind": .string("title")],
            ["kind": .string("season"), "title": title],
            ["kind": .string("delivery"), "title": title, "provider": .string("simkl")],
            ["kind": .string("unknown"), "title": title],
        ] {
            #expect(throws: LibraryDocument.DocumentError.identity) { try LibraryDocument(body: body) }
        }
    }

    @Test("a newer document is read for what this build knows, never written, and asks for an update")
    func newerDocumentIsReadOnly() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let store = InMemoryLibraryStore()
        let tv = try log(edge, store: store)
        await tv.sync()
        let future = try title(550, format: 5)
        let sealed = try LibraryWire.seal(Data(try JSONEncoder().encode(future.json)), name: future.name, keys: keys)
        inject(sealed, into: edge)
        await tv.sync()
        #expect(await tv.format.updateRequired)
        let record = try #require(await store.item(MediaIdentifier(550, .movie)))
        #expect(record.status.value == .watchlist)

        try await store.upsert(LibraryStateMachine.markWatched(record, at: at(300)))
        await tv.sync()
        #expect(edge.state.withLock { $0.rows[sealed.k]?.v } == sealed.v, "never rewritten")
    }

    @Test("an unreadable row is ignored for state and pauses delivery")
    func unreadableRowPausesDelivery() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let tv = try log(edge)
        await tv.sync()
        let garbage = try LibraryWire.seal(Data([0x00, 0xFF, 0xFF]), name: "title:movie:9", keys: keys)
        inject(garbage, into: edge)
        await tv.sync()
        #expect(await tv.blocked[garbage.k] != nil)
        #expect(await !tv.deliverV4(provider: "simkl", account: "42", tracker: V4Tracker(), device: device, now: at(1)))
    }

    // MARK: Two writers (§8)

    @Test("two TVs editing one title document converge through its compare-and-set")
    func concurrentDocumentEdits() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let (storeA, storeB) = (InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0),
                                                                    at: at(1))]), InMemoryLibraryStore())
        let tvA = try log(edge, store: storeA)
        let tvB = try log(edge, store: storeB, device: "bbbbbbbbbbbbbbbb")
        await tvA.sync()
        await tvB.sync()
        try await storeA.upsert(LibraryStateMachine.markWatched(try #require(await storeA.item(dune)), at: at(10)))
        try await storeB.upsert(LibraryStateMachine.react(try #require(await storeB.item(dune)), .love, at: at(11)))
        await tvA.sync()
        await tvB.sync()   // stale: A's document comes back in the conflict and B's edit merges onto it
        await tvA.sync()
        for store in [storeA, storeB] {
            let record = try #require(await store.item(dune))
            #expect(record.status.value == .watched && record.reaction.value == .love)
        }

        // Past den-edge's conflict budget the row isn't in the answer: the next pull reads it.
        try await storeA.upsert(LibraryStateMachine.react(try #require(await storeA.item(dune)), .like, at: at(20)))
        try await storeB.upsert(LibraryStateMachine.markWatched(try #require(await storeB.item(dune)), at: at(21)))
        await tvA.sync()
        edge.state.withLock { $0.omitConflicts = true }
        await tvB.sync()
        edge.state.withLock { $0.omitConflicts = false }
        await tvB.sync()
        #expect(await storeB.item(dune)?.reaction.value == .like)
    }

    @Test("rows of a newer framing and of unknown kinds arrive through the log; what's blocked survives a relaunch")
    func blockedRowsThroughTheLog() async throws {
        try await withLibraryLogFixture(prefix: "library-v4-blocked") { fixture in
            let edge = FakeLibraryEdge(missing: true)
            let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
            let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist,
                                                             addedAt: at(0), at: at(1))])
            let tv = try fixture.log { path in
                try LibraryLog(store: store, client: client, keys: keys, device: device, statePath: path)
            }
            await tv.sync()
            let newer = try LibraryWire.seal(Data([0x02, 0x00]), name: "title:movie:77", keys: keys)
            let unknown = try LibraryWire.seal(Data(#"{"kind":"zzz"}"#.utf8), name: "zzz:1", keys: keys)
            inject(newer, into: edge)
            inject(unknown, into: edge)
            await tv.sync()
            #expect(await tv.format.updateRequired)
            #expect(await tv.blocked[newer.k]?.hasPrefix("newer:") == true)
            #expect(await tv.blocked[unknown.k] == nil, "an unknown kind is kept, not blocked")

            let relaunched = try fixture.log { path in
                try LibraryLog(store: store, client: client, keys: keys, device: device, statePath: path)
            }
            #expect(await relaunched.format.updateRequired)

            // The same key rewritten as a readable document clears it.
            let readable = try LibraryWire.seal(.document(try title(77)), keys: keys, write: true)
            #expect(readable.k == newer.k)
            inject(readable, into: edge)
            await relaunched.sync()
            #expect(await relaunched.blocked.isEmpty)
            #expect(await !relaunched.format.updateRequired)
        }
    }
}
