import Testing
@testable import DenKit

/// Current-format film projection and tracker delivery. These used to share a suite with the retired v3-to-v4
/// switch; keeping them here makes the supported path explicit and keeps its transport exercised directly.
@Suite("Library v4 current-format behavior")
struct LibraryV4CurrentTests: LibraryV4Testing {
    @Test("SIMKL delivery sends once, settles into a delivery document, and sends nothing twice")
    func deliveryIsExactlyOnce() async throws {
        let edge = FakeLibraryEdge()
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watched, progress: 1, addedAt: at(0),
                                                        watchedAt: at(30), at: at(30))])
        let tv = try await currentLibrary(edge, store: store)

        let tracker = V4Tracker()
        #expect(await deliverAfterNewStore(tv, tracker, at: 50))
        #expect(tracker.sent.withLock(\.watched) == 1)
        let receipt = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "dlv:simkl:42:movie:693134" })
        #expect(receipt.body["entries"]?.object?["watch"] != nil)

        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(700)))
        #expect(tracker.sent.withLock(\.watched) == 1)
    }

    @Test("a lease taken by another device mid-pass stops the pass before its next request")
    func leaseCheckedBeforeEachDocument() async throws {
        let edge = FakeLibraryEdge()
        let other = MediaIdentifier(550, .movie)
        let tv = try await currentLibrary(edge, store: InMemoryLibraryStore([
            LibraryRecord(id: other, status: .watched, progress: 1, addedAt: at(0), watchedAt: at(2), at: at(2)),
            LibraryRecord(id: dune, status: .watched, progress: 1, addedAt: at(0), watchedAt: at(3), at: at(3)),
        ]))
        let key = await tv.rowKey("set:deliver:simkl:42")
        var foreign = try #require(await tv.known[key]?.row.settings)
        foreign.values["lease"] = WireStamped(.stringArray(["bbbbbbbbbbbbbbbb", "99"]),
            at: WireStamp(t: TitleRow.milliseconds(at(900)), c: 0, d: "bbbbbbbbbbbbbbbb"))
        let sealed = try LibraryWire.seal(.settings(foreign), keys: keys)
        let tracker = V4Tracker(onWatched: { inject(sealed, into: edge) })
        #expect(await !deliverAfterNewStore(tv, tracker, at: 30))
        #expect(tracker.sent.withLock(\.watched) == 1, "the second film waits for the lease's holder")
    }

    @Test("a film finished on the TV records its viewing's play, and the next push writes nothing")
    func filmFinishRecordsAPlay() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1))])
        let tv = try log(edge, store: store)
        await tv.sync()
        let record = try #require(await store.item(dune))
        try await store.upsert(LibraryStateMachine.updateProgress(record, to: 0.4, at: at(10)))
        await tv.sync()
        try await store.upsert(LibraryStateMachine.updateProgress(try #require(await store.item(dune)),
                                                                  to: 1, at: at(20)))
        await tv.sync()

        let film = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "title:movie:693134" })
        #expect(film.body["status"]?.object?["value"] == .string("watched"))
        let plays = film.body["watch"]?.object?["plays"]?.object ?? [:]
        #expect(plays.values.contains(.number(Double(TitleRow.milliseconds(at(20))))), "the viewing's play")

        let writes = edge.state.withLock(\.writes)
        await tv.sync()
        #expect(edge.state.withLock(\.writes) == writes)
    }

    @Test("progress saved through the credits after a film finishes stays one play in one viewing")
    func creditsTicksAddNoPlays() async throws {
        let edge = FakeLibraryEdge(missing: true)
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1))])
        let tv = try log(edge, store: store)
        await tv.sync()
        try await store.upsert(LibraryStateMachine.updateProgress(try #require(await store.item(dune)),
                                                                  to: 0.4, at: at(10)))
        await tv.sync()
        for (i, fraction) in [0.95, 0.96, 0.97, 0.98, 0.99, 1].enumerated() {
            try await store.upsert(LibraryStateMachine.updateProgress(try #require(await store.item(dune)),
                                                                      to: fraction,
                                                                      at: at(20 + Double(i) * 30)))
            await tv.sync()
        }

        let film = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "title:movie:693134" })
        let plays = film.body["watch"]?.object?["plays"]?.object ?? [:]
        #expect(plays.count == 1, "one viewing finished once")
        #expect(plays["0"] == .number(Double(TitleRow.milliseconds(at(20)))))
        #expect(film.body["resume"]?.object?["viewing"] == .number(0))
    }

    @Test("a film un-watched on the TV writes watch.cleared and reaches SIMKL as an un-watch")
    func filmUnwatchIsDelivered() async throws {
        let edge = FakeLibraryEdge()
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watched, progress: 1, addedAt: at(0),
                                                        watchedAt: at(2), at: at(2))])
        let tv = try await currentLibrary(edge, store: store)
        let tracker = V4Tracker(watched: [WatchedMark(item: TrackedItem(id: dune), watchedAt: at(2))])
        #expect(await deliverAfterNewStore(tv, tracker, at: 30))

        try await store.upsert(LibraryStateMachine.unwatch(try #require(await store.item(dune)), at: at(700)))
        await tv.sync()
        let film = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "title:movie:693134" })
        let cleared = film.body["watch"]?.object?["cleared"]
        #expect(cleared != nil && cleared != .null)

        let documents = await tv.known.values.compactMap { $0.row.document?.json }
        let pending = try SyncCore.pendingTargets(documents: documents, deliver: .object([
            "provider": .string("simkl"), "account": .string("42"),
            "since": .array([.number(0), .number(0), .string("")]), "removals_sent": .array([]),
        ]), now: at(710))
        #expect(pending.commands.contains { $0.object?["kind"] == .string("unwatched") })
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(720)))
        #expect(tracker.sent.withLock(\.unwatched) == 1)
    }

    @Test("an episode marked, then un-watched, goes to its season document and to SIMKL by its coordinates")
    func episodeMarksAndDelivery() async throws {
        let edge = FakeLibraryEdge()
        let episodes = FakeEpisodes()
        let tv = try await currentLibrary(edge, store: InMemoryLibraryStore(), episodes: episodes)

        await episodes.set(EpisodeState(series: severance, season: 2, episode: 4, progress: 1, progressAt: at(30)))
        await tv.sync()
        let tracker = V4Tracker()
        #expect(await deliverAfterNewStore(tv, tracker, at: 40))
        #expect(tracker.sent.withLock(\.watched) == 1)
        #expect(await tv.known.values.contains { $0.row.document?.name == "dlv:simkl:42:tv:95396:2" })

        var unwatched = EpisodeState(series: severance, season: 2, episode: 4, progress: 1, progressAt: at(30))
        unwatched.unwatchedAt = at(650)
        await episodes.set(unwatched)
        await tv.sync()
        let season = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "season:tv:95396:2" })
        let register = season.body["episodes"]?.object?["4"]?.object
        #expect(register?["cleared"] != nil && register?["cleared"] != .null)
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(660)))
        #expect(tracker.sent.withLock(\.unwatched) == 0)
        let receipt = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "dlv:simkl:42:tv:95396:2" })
        #expect(receipt.body["entries"]?.object?["4"]?.array?.first == .string("u"))
    }

    @Test("a lease another TV holds is taken only after ten unchanged minutes")
    func foreignLease() async throws {
        let edge = FakeLibraryEdge()
        let tv = try await currentLibrary(edge, store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watched, progress: 1, addedAt: at(0), watchedAt: at(2), at: at(2)),
        ]))
        let key = await tv.rowKey("set:deliver:simkl:42")
        var delivery = try #require(await tv.known[key]?.row.settings)
        delivery.values["lease"] = WireStamped(.stringArray(["bbbbbbbbbbbbbbbb", "7"]),
            at: WireStamp(t: TitleRow.milliseconds(at(21)), c: 0, d: "bbbbbbbbbbbbbbbb"))
        #expect(try await tv.writeV3Exact(.settings(delivery), basedOn: tv.known[key]?.seq ?? 0))

        let tracker = V4Tracker()
        #expect(await !tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(30)))
        #expect(await !tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(629)))
        #expect(await tv.deliverV4(provider: "simkl", account: "42", tracker: tracker, device: device, now: at(630)))
        #expect(tracker.sent.withLock(\.watched) == 1)
        let lease = await tv.known[key]?.row.settings?.values["lease"]?.value?.stringArrayValue
        #expect(lease == [device, "8"], "a take's epoch exceeds the one it took over")
    }
}
