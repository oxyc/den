import CryptoKit
import Foundation
import Testing
@testable import DenKit

private struct RefusingLibraryEdge: HTTPClient {
    let status: Int
    let body: String
    let generation: String?
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let headers = generation.map { ["x-den-generation": $0, "x-den-wire-min": "3"] }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status,
            httpVersion: nil, headerFields: headers)!)
    }
}

/// Exercises the production `URLSession` seam rather than returning a response tuple directly from a fake.
private final class WireMinimumProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let wire = request.value(forHTTPHeaderField: "x-den-wire")
        let status = wire == "4" ? 426 : 400
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["x-den-wire-min": "5"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error":"upgrade_required","min":5}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// The transport refusal regressions belong beside the route harness above.
@Suite("Library record log (P2)")
struct LibraryLogTests {
    @Test("rewrite batches obey both den-edge limits")
    func rewriteBatchLimits() throws {
        let writes = (0..<250).map {
            LibraryLogClient.Write(k: String($0), base: 0, v: String(repeating: "x", count: 20_000))
        }
        let batches = try LibraryLogClient.rewriteBatches(writes)
        #expect(batches.flatMap { $0 }.count == writes.count)
        for batch in batches {
            #expect(batch.count <= LibraryLogClient.maxWrites)
            #expect(try JSONEncoder().encode(["writes": batch]).count <= LibraryLogClient.maxRewriteBodyBytes)
        }
    }

    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
    private let edge = FakeLibraryEdge()
    private let dune = MediaIdentifier(693134, .movie)
    private let severance = MediaIdentifier(95396, .tv)
    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_789_000_000 + seconds) }

    private func device(_ id: String, store: any LibraryStore = InMemoryLibraryStore(),
                        statePath: String = ":memory:") throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: store, client: client, keys: keys, device: id, statePath: statePath)
    }

    @Test("a v4 build announces wire 4 on every library route")
    func test_readyWireHeader() async throws {
        let tv = try device("1111111111111111")
        await tv.sync()
        #expect(!edge.state.withLock(\.wireVersions).isEmpty)
        #expect(edge.state.withLock(\.wireVersions).allSatisfy { $0 == "4" })
        #expect(edge.state.withLock(\.generationHeaders).allSatisfy { !$0.isEmpty })
    }

    @Test("switch refusals are distinct and carry the replacement generation")
    func testSwitchRefusals() async {
        func client(_ status: Int, _ body: String, generation: String? = nil) -> LibraryLogClient {
            LibraryLogClient(http: RefusingLibraryEdge(status: status, body: body, generation: generation),
                             baseURL: URL(string: "https://edge.example")!, keys: keys)
        }
        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: 3)) {
            _ = try await client(426, #"{"error":"upgrade_required","min":3}"#).changes(since: 0)
        }
        await #expect(throws: LibraryLogClient.LogError.generationChanged("next")) {
            _ = try await client(409, #"{"error":"generation_changed"}"#, generation: "next")
                .batch([])
        }
        await #expect(throws: LibraryLogClient.LogError.rewriteInProgress(retryAfter: nil)) {
            _ = try await client(409, #"{"error":"rewrite_in_progress"}"#).batch([])
        }
        await #expect(throws: LibraryLogClient.LogError.profileSetupInProgress) {
            _ = try await client(409, #"{"error":"migration_in_progress"}"#).batch([])
        }
    }

    @Test("an exclusive profile setup latches household writes off while reads remain a separate path")
    func profileSetupPausesAutomaticWrites() async throws {
        let store = InMemoryLibraryStore([
            LibraryStateMachine.addToWatchlist(
                LibraryRecord(id: dune, addedAt: at(0), at: at(0)), at: at(1)
            ),
        ])
        let client = LibraryLogClient(
            http: RefusingLibraryEdge(status: 409, body: #"{"error":"migration_in_progress"}"#,
                                      generation: nil),
            baseURL: URL(string: "https://edge.example")!, keys: keys
        )
        let log = try LibraryLog(store: store, client: client, keys: keys,
                                 device: "aaaaaaaaaaaaaaaa", statePath: ":memory:")
        #expect(await log.push() == 0)
        #expect(await log.format.profileSetupInProgress)
        #expect(await log.push() == 0, "the latched second pass must not retry the refused mutation")
        try await log.clearProfileSetupInProgress()
        #expect(!(await log.format.profileSetupInProgress))
    }

    @Test("the production URLSession path sends wire 4 and preserves den-edge's 426 update requirement")
    func testURLSessionWireMinimumRefusal() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WireMinimumProtocol.self]
        let session = URLSession(configuration: config)
        let client = LibraryLogClient(http: session, baseURL: URL(string: "https://edge.example")!, keys: keys)
        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: 5)) {
            _ = try await client.changes(since: 0)
        }
    }

    @Test("every library-route 426 remains update-required when its JSON body is unavailable")
    func testBodylessWireMinimumRefusal() async {
        let client = LibraryLogClient(
            http: RefusingLibraryEdge(status: 426, body: "gateway response", generation: nil),
            baseURL: URL(string: "https://edge.example")!, keys: keys
        )
        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: nil)) {
            _ = try await client.changes(since: 0)
        }
    }

    @Test("a 426 retains its redundant minimum when only the response header survives")
    func testHeaderOnlyWireMinimumRefusal() async {
        let client = LibraryLogClient(
            http: RefusingLibraryEdge(status: 426, body: "gateway response", generation: "gen1"),
            baseURL: URL(string: "https://edge.example")!, keys: keys
        )
        await #expect(throws: LibraryLogClient.LogError.upgradeRequired(minimum: 3)) {
            _ = try await client.changes(since: 0)
        }
    }

    @Test("one TV's library reaches another through the log, display left to the reader")
    func test_libraryTravels() async throws {
        let first = InMemoryLibraryStore([
            LibraryStateMachine.addToWatchlist(LibraryRecord(id: dune, addedAt: at(0), title: "Dune", at: at(0)), at: at(1)),
            LibraryStateMachine.markWatched(LibraryRecord(id: severance, addedAt: at(0), at: at(0)), at: at(2)),
        ])
        try await device("1111111111111111", store: first).sync()

        let second = InMemoryLibraryStore()
        #expect(try await device("2222222222222222", store: second).sync() == 2)
        #expect(await second.item(dune)?.status.value == .watchlist)
        #expect(await second.item(severance)?.status.value == .watched)
        #expect(await second.item(dune)?.title == "", "no TMDB display travels")
        #expect(await second.item(dune)?.addedAt == at(0))
    }

    @Test("relaunch restores exact remote playback from the sealed cursor")
    func remotePlaybackRestoresFromCursor() async throws {
        try await withLibraryLogFixture(prefix: "remote-play-cursor") { fixture in
            let now = Date()
            let playing = LibraryStateMachine.updateProgress(
                LibraryRecord(id: dune, addedAt: now, title: "Dune", at: now), to: 0.4, at: now
            )
            try await device("1111111111111111", store: InMemoryLibraryStore([playing])).sync()

            let reader = try fixture.log { try device("2222222222222222", statePath: $0) }
            _ = await reader.sync()
            #expect(await reader.remotePlaySnapshot().exactControlPlays(now: now).count == 1)

            let relaunched = try fixture.log { try device("2222222222222222", statePath: $0) }
            let restored = await relaunched.remotePlaySnapshot().exactControlPlays(now: now)
            #expect(restored.count == 1)
            #expect(restored.first?.device == "1111111111111111")
            #expect(restored.first?.identifier == dune)
        }
    }

    @Test("edits on two devices converge, a stale write merging on top of the row that beat it")
    func test_concurrentEditsConverge() async throws {
        let seed = LibraryStateMachine.addToWatchlist(LibraryRecord(id: dune, addedAt: at(0), at: at(0)), at: at(1))
        let (storeA, storeB) = (InMemoryLibraryStore([seed]), InMemoryLibraryStore())
        let (tvA, tvB) = (try device("aaaaaaaaaaaaaaaa", store: storeA),
                          try device("bbbbbbbbbbbbbbbb", store: storeB))
        await tvA.sync()
        await tvB.sync()

        // A marks it watched and B reacts to it, both before seeing the other's edit.
        try await storeA.upsert(LibraryStateMachine.markWatched(try #require(await storeA.item(dune)), at: at(10)))
        try await storeB.upsert(LibraryStateMachine.react(try #require(await storeB.item(dune)), .love, at: at(11)))
        #expect(await tvA.push() == 0)
        #expect(await tvB.push() == 1, "B's write was stale: A's row comes back and lands in B's store")
        await tvA.sync()

        for store in [storeA, storeB] {
            let record = try #require(await store.item(dune))
            #expect(record.status.value == .watched)
            #expect(record.reaction.value == .love)
        }
        #expect(await tvA.push() == 0)
        #expect(await tvB.push() == 0)
        #expect(edge.state.withLock(\.writes) == 3, "the seed, A's edit, B's merged edit — no echoes")
    }

    @Test("a relaunch neither re-reads the log nor rewrites unchanged rows")
    func test_stateSurvivesRelaunch() async throws {
        try await withLibraryLogFixture(prefix: "library-log-relaunch") { fixture in
            let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist,
                                                             addedAt: at(0), at: at(0))])
            try await fixture.log { try device("1111111111111111", store: store, statePath: $0) }.sync()
            let relaunched = try fixture.log { try device("1111111111111111", store: store, statePath: $0) }
            #expect(await relaunched.head == 1)
            await relaunched.sync()
            #expect(edge.state.withLock(\.writes) == 1)
        }
    }

    @Test("after den-edge's store is restored from an older backup, a device reads it from the start and writes back what it lost")
    func test_restoredStoreHeals() async throws {
        try await withLibraryLogFixture(prefix: "library-log-restored-store") { fixture in
            let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist,
                                                             addedAt: at(0), at: at(0))])
            let tv = try fixture.log { try device("1111111111111111", store: store, statePath: $0) }
            await tv.sync()
            let monday = edge.state.withLock { $0 }   // the night's backup

            // Tuesday: the TV adds a series, and den-edge's log moves on.
            try await store.upsert(LibraryRecord(id: severance, status: .watchlist,
                                                 addedAt: at(10), at: at(10)))
            await tv.sync()
            #expect(edge.state.withLock(\.head) == 2)

            // Wednesday: Monday's backup is restored, and the restored store has a new generation.
            edge.state.withLock { state in
                state = monday
                state.generation = "gen2"
            }
            await tv.sync()
            #expect(await tv.generation == "gen2")
            #expect(edge.state.withLock(\.memberRegistrations) == 2,
                    "the restored store receives the lost member proof again")

            let fresh = InMemoryLibraryStore()
            try await device("2222222222222222", store: fresh).sync()
            #expect(await fresh.item(severance)?.status.value == .watchlist,
                    "Tuesday's add came back from the TV")
            #expect(await fresh.item(dune)?.status.value == .watchlist)
            #expect(await tv.head == edge.state.withLock(\.head), "the TV read the restored store to its end")
        }
    }

    @Test("the first generation a device sees is only remembered")
    func test_firstGenerationIsRemembered() async throws {
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(0))])
        let tv = try device("1111111111111111", store: store)
        await tv.sync()
        #expect(await tv.generation == "gen1")
        #expect(edge.state.withLock(\.writes) == 1, "nothing was written twice")
    }

    @Test("what the TV doesn't hold — a web dismissal, a newer client's field — survives the TV's next write")
    func test_rewritesKeepWhatTheTVDoesNotHold() async throws {
        let tv = InMemoryLibraryStore([LibraryRecord(id: dune, status: .inProgress, progress: 0.4, addedAt: at(0), at: at(0))])
        let log = try device("1111111111111111", store: tv)
        await log.sync()

        // The web dismisses it from Continue Watching and adds a field this build doesn't know.
        let k = try #require(await log.known.keys.first)
        var document = try #require(await log.known[k]?.row.document)
        var body = document.body
        body["dismissed"] = .object([
            "value": .bool(true),
            "at": .array([.number(Double(TitleRow.milliseconds(at(20)))), .number(0),
                          .string("cccccccccccccccc")]),
        ])
        body["future"] = .string("kept")
        document = try LibraryDocument(body: body)
        let sealed: (k: String, v: String)
        do {
            sealed = try LibraryWire.seal(.document(document), keys: keys)
        } catch {
            Issue.record("sealing the web document failed: \(error)")
            return
        }
        edge.state.withLock { state in
            state.head += 1
            state.rows[k] = LibraryLogClient.Entry(k: k, seq: state.head, v: sealed.v)
        }

        try await tv.upsert(LibraryStateMachine.updateProgress(try #require(await tv.item(dune)), to: 0.6, at: at(30)))
        await log.sync()

        let stored = try #require(edge.state.withLock { $0.rows[k] })
        guard case .row(.document(let final)) = LibraryWire.openEntry(k: k, v: stored.v, keys: keys) else {
            Issue.record("the merged title document no longer opens")
            return
        }
        #expect(final.titleRow?.resume.value == 0.6)
        #expect(final.titleRow?.dismissed.value == true)
        #expect(final.body["future"] == .string("kept"))
    }

    /// The epic's P2 acceptance: a library the size of a long-time user's goes up in batches, comes down in pages,
    /// arrives identical, and a second sync on either side writes nothing.
    @Test("a 3,000-record library round-trips")
    func test_largeLibraryRoundTrips() async throws {
        let statuses: [WatchStatus] = [.watchlist, .inProgress, .watched]
        let records = (0..<3000).map { i -> LibraryRecord in
            var record = LibraryRecord(id: MediaIdentifier(100_000 + i, i.isMultiple(of: 3) ? .tv : .movie),
                                       status: statuses[i % 3], progress: i % 3 == 1 ? 0.5 : (i % 3 == 2 ? 1 : 0),
                                       reaction: i.isMultiple(of: 7) ? .love : nil, addedAt: at(Double(i)), at: at(Double(i)))
            record.timeSeconds = i % 3 == 1 ? 1200 : nil
            return record
        }
        let (first, second) = (InMemoryLibraryStore(records), InMemoryLibraryStore())
        let (tvA, tvB) = (try device("1111111111111111", store: first),
                          try device("2222222222222222", store: second))

        await tvA.sync()
        #expect(edge.state.withLock(\.writes) == 3000)
        #expect(await tvB.sync() == 3000)

        let arrived = Dictionary(uniqueKeysWithValues: await second.allIncludingTombstones().map { ($0.id, $0) })
        for record in records {
            let copy = try #require(arrived[record.id])
            guard copy.status == record.status && copy.progress == record.progress && copy.reaction == record.reaction
                    && copy.timeSeconds == record.timeSeconds && copy.addedAt == record.addedAt else {
                let detail = "\(record.id): expected status=\(record.status), progress=\(record.progress), "
                    + "seconds=\(String(describing: record.timeSeconds)); got status=\(copy.status), "
                    + "progress=\(copy.progress), seconds=\(String(describing: copy.timeSeconds))"
                Issue.record(Comment(rawValue: detail))
                break
            }
        }
        await tvA.sync()
        await tvB.sync()
        #expect(edge.state.withLock(\.writes) == 3000, "nothing echoes back")
    }

    @Test("an echo of a remote edit keeps the remote stamp")
    func test_echoKeepsRemoteStamp() throws {
        let remote = WireStamp(t: TitleRow.milliseconds(at(5)), c: 2, d: "web1")
        let known = TitleRow(schema: 2, title: WireTitle(type: .movie, id: 693134),
                             status: WireStamped(.watchlist, at: remote),
                             resume: WireProgress(value: 0, at: .zero, viewing: 0),
                             reaction: WireStamped(nil, at: .zero), deleted: WireStamped(false, at: .zero),
                             dismissed: WireStamped(false, at: .zero), episodesReset: nil,
                             addedAt: TitleRow.milliseconds(at(0)), watchedAt: nil)
        let record = try #require(LibraryRecord.from(known, local: nil))
        let echoed = TitleRow(record: record, device: "tv1", known: known)
        #expect(echoed == known)
    }
}
