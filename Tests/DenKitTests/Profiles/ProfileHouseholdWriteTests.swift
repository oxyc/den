import Compression
import Foundation
import Synchronization
import Testing
@testable import DenKit

private actor HouseholdSettings: SettingsSyncing {
    func settings() -> [String: [String: ConfigValue?]] {
        ["keys": ["tmdb": .string("tmdb-key"), "simkl": .string("simkl-token")],
         "prefs": ["den.hideAnime": .bool(true)]]
    }

    func apply(_ changes: [String: [String: ConfigValue?]]) {}
}

/// A household split into profiles takes no profile's activity (profiles-v1 §2), and a TV that held it before the
/// split adopts the split instead of restoring into it (§8.2).
@Suite("Profile-aware household writes")
struct ProfileHouseholdWriteTests: LibraryV4Testing {
    private let ownerID = "00112233445566778899aabbccddeeff"
    private let kidID = "11112222333344445555666677778888"

    @Test("a TV that held the household before its split writes none of it back")
    func splitIsAdoptedNotRestored() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 4)
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1))])
        let episodes = FakeEpisodes()
        await episodes.set(EpisodeState(series: severance, season: 1, episode: 3, progress: 0.4,
                                        progressAt: at(2), seconds: 1200))
        let tv = try householdLog(edge, store: store, episodes: episodes)
        _ = await tv.sync()
        #expect(names(in: edge).contains("title:movie:\(dune.id.rawValue)"), "the TV wrote the household before the split")

        // The split commits: den-edge keeps the household alone, at wire minimum 5, in a new generation.
        let profiles = try directoryRow()
        edge.state.withLock { state in
            state.rows = [profiles.k: LibraryLogClient.Entry(k: profiles.k, seq: 1, v: profiles.v)]
            state.head = 1
            state.generation = "gen-split"
            state.wireMinimum = 5
        }
        _ = await tv.sync()
        _ = await tv.sync()

        #expect(names(in: edge) == ["profiles"], "nothing the TV held before the split is written back")
        #expect(await tv.profileAwareHousehold)
    }

    @Test("playback on a split household writes nothing profile-scoped to it; set:keys keeps its household half")
    func playbackStaysOutOfTheHousehold() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 5)
        inject(try directoryRow(), into: edge)
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1))])
        let episodes = FakeEpisodes()
        let tv = try householdLog(edge, store: store, episodes: episodes, settings: HouseholdSettings())
        _ = await tv.sync()

        // Playing: a film's position and an episode's, as the player saves them.
        let record = try #require(await store.item(dune))
        try await store.upsert(LibraryStateMachine.updateProgress(record, to: 0.3, at: at(10)))
        await episodes.set(EpisodeState(series: severance, season: 1, episode: 4, progress: 0.5,
                                        progressAt: at(11), seconds: 1500))
        _ = await tv.sync()

        #expect(names(in: edge) == ["profiles", "set:keys"])
        let keys = try #require(rows(in: edge).compactMap(\.settings).first { $0.name == "keys" })
        #expect(Set(keys.values.keys) == ["tmdb"], "simkl is the Owner's key, never the household's")
        let writes = edge.state.withLock(\.writes)
        _ = await tv.sync()
        #expect(edge.state.withLock(\.writes) == writes, "the household half of set:keys is not rewritten each sync")
    }

    @Test("an exact write of a profile row is refused before it reaches the household")
    func exactWriteIsRefused() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 5)
        inject(try directoryRow(), into: edge)
        let tv = try householdLog(edge)
        _ = await tv.sync()
        let lease = SettingsRow(schema: 3, name: "deliver:simkl:42",
                                values: ["since": WireStamped(.string("x"), at: WireStamp(t: 1, c: 0, d: device))])
        #expect(!(try await tv.writeV3Exact(.settings(lease), basedOn: 0)))
        #expect(names(in: edge) == ["profiles"])
    }

    @Test("refused household-row diagnostics disclose no row, title, provider, profile, or core identity")
    // swiftlint:disable:next function_body_length
    func refusalDiagnosticsAreContentFree() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 5)
        inject(try directoryRow(), into: edge)
        let tv = try householdLog(edge)
        _ = await tv.sync()

        let osEquivalent = RingBufferSink(capacity: 20)
        let diagnosticsRing = RingBufferSink(capacity: 20)
        let remoteEquivalent = RingBufferSink(capacity: 20)
        let diagnostics = DenLog(sinks: [osEquivalent, diagnosticsRing, remoteEquivalent], minLevel: .debug)
        let rows: [WireRow] = [
            .document(try title(550)),
            .episode(EpisodeRow(
                schema: 2, title: WireTitle(type: .tv, id: 245_441), season: 1, episode: 5,
                progress: WireProgress(value: 0.4, at: WireStamp(t: 1, c: 0, d: device), viewing: 1)
            )),
            .settings(SettingsRow(
                schema: 3, name: "deliver:provider-sentinel:epoch-sentinel",
                values: ["since": WireStamped(.string("delivery-value-sentinel"),
                                                at: WireStamp(t: 2, c: 0, d: device))]
            )),
        ]
        for row in rows {
            #expect(!(try await tv.writeV3Exact(row, basedOn: 0, diagnostics: diagnostics)))
        }

        let future = WireRow.settings(SettingsRow(
            schema: 99, name: "future-profile-sentinel:åäö", values: [:],
            unknown: ["future-field-sentinel": .string("future-value-sentinel")]
        ))
        let refused = try await SyncCoreTesting.$refusal.withValue({ request in
            guard request["op"] == .string("profile_household_write") else { return }
            throw SyncCore.Failure.rejected("core-error-sentinel")
        }, operation: {
            try await tv.writeV3Exact(future, basedOn: 0, diagnostics: diagnostics)
        })
        #expect(!refused)

        let auditLease = SettingsRow(
            schema: 3, name: "deliver:audit-provider-sentinel:audit-epoch-sentinel",
            values: ["since": WireStamped(.string("audit-value-sentinel"),
                                           at: WireStamp(t: 3, c: 0, d: device))]
        )
        let sealed = try LibraryWire.seal(.settings(auditLease), keys: keys)
        edge.state.withLock { state in
            state.head += 1
            state.rows[sealed.k] = LibraryLogClient.Entry(k: sealed.k, seq: state.head, v: sealed.v)
        }
        let writesBeforeAudit = edge.state.withLock(\.writes)
        _ = await tv.pull()
        let auditCalled = Mutex(false)
        await SyncCoreTesting.$refusal.withValue({ request in
            guard request["op"] == .string("profile_household_audit") else { return }
            auditCalled.withLock { $0 = true }
            throw SyncCore.Failure.rejected("audit-core-error-sentinel")
        }, operation: {
            await tv.auditProfileHousehold(diagnostics: diagnostics)
        })
        #expect(auditCalled.withLock { $0 }, "the injected refusal must exercise the household-audit catch")
        #expect(edge.state.withLock(\.writes) == writesBeforeAudit,
                "privacy-safe diagnostics must not change the refusal boundary")
        diagnostics.flush()

        let forbidden = [
            "title:movie:550", "245441", "provider-sentinel", "epoch-sentinel", "delivery-value-sentinel",
            "future-profile-sentinel", "future-field-sentinel", "future-value-sentinel", "core-error-sentinel", "åäö",
            "audit-provider-sentinel", "audit-epoch-sentinel", "audit-value-sentinel", "audit-core-error-sentinel",
        ]
        for sink in [osEquivalent, diagnosticsRing, remoteEquivalent] {
            let output = sink.snapshot().map(\.message).joined(separator: "\n")
            #expect(output.contains("profile-owned row not written to the household"))
            #expect(output.contains("den-core could not judge a row for the household"))
            #expect(output.contains("den-core could not audit the household — no repair performed"))
            for value in forbidden { #expect(!output.contains(value)) }
        }
        let report = DiagnosticsBundle.build(appVersion: "1", denKitVersion: "1", engine: "test",
                                             events: diagnosticsRing.snapshot())
        for value in forbidden { #expect(!report.contains(value)) }
    }

    @Test("the household audit asks den-core again only when the remembered rows moved")
    func auditOnlyWhenRowsMoved() async throws {
        let edge = FakeLibraryEdge(wireMinimum: 5)
        inject(try directoryRow(), into: edge)
        let tv = try householdLog(edge, settings: HouseholdSettings())
        _ = await tv.sync()
        _ = await tv.sync()   // settles what the first one wrote

        let quiet = SyncCoreTally()
        await SyncCoreTally.$current.withValue(quiet) { _ = await tv.sync() }
        #expect(quiet.byOp["profile_household_audit"] == nil, "nothing moved: \(quiet.byOp)")

        let lease = SettingsRow(schema: 3, name: "trust",
                                values: ["https://a.example": WireStamped(.string("k"), at: WireStamp(t: 9, c: 0, d: "ffff"))])
        let sealed = try LibraryWire.seal(.settings(lease), keys: keys)
        edge.state.withLock { state in
            state.head += 1
            state.rows[sealed.k] = LibraryLogClient.Entry(k: sealed.k, seq: state.head, v: sealed.v)
        }
        let moved = SyncCoreTally()
        await SyncCoreTally.$current.withValue(moved) { _ = await tv.sync() }
        #expect(moved.byOp["profile_household_audit"] == 1, "a pulled row is audited: \(moved.byOp)")
    }

    /// The household log's store is the legacy Owner graph the split left behind. Its tracker commands have no
    /// account to go to (each profile delivers from its own library), so it is never folded for them; a library
    /// that is not split still is.
    @Test("a split household reconciles no tracker commands from the graph it left behind")
    func splitHouseholdReconcilesNoTrackerCommands() async throws {
        let handed = Mutex(0)
        var feed = LibraryLog.TrackerFeed(since: at(0), send: { _ in })
        feed.reconcileEvents = { _ in handed.withLock { $0 += 1 } }
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(1))])

        let split = FakeLibraryEdge(wireMinimum: 5)
        inject(try directoryRow(), into: split)
        let household = try householdLog(split, store: store, trackerFeed: feed)
        _ = await household.sync()
        #expect(await household.profileAwareHousehold)
        #expect(handed.withLock { $0 } == 0, "no commands handed over")
        #expect(await household.libraryPasses == 0, "the legacy graph is read neither to stage nor to reconcile")

        let whole = try householdLog(FakeLibraryEdge(wireMinimum: 4), store: store, trackerFeed: feed)
        _ = await whole.sync()
        #expect(handed.withLock { $0 } == 1, "a library that is not split still reconciles")
    }

    // MARK: Fixtures

    /// The household as the app opens it: wire 5 (`AppModel.makeLibrarySync`).
    private func householdLog(_ edge: FakeLibraryEdge, store: any LibraryStore = InMemoryLibraryStore(),
                              episodes: FakeEpisodes? = nil,
                              settings: (any SettingsSyncing)? = nil,
                              trackerFeed: LibraryLog.TrackerFeed? = nil) throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys,
                                      wireVersion: 5)
        return try LibraryLog(store: store, episodes: episodes, settings: settings, client: client, keys: keys,
                              device: device, statePath: ":memory:", trackerFeed: trackerFeed)
    }

    private func rows(in edge: FakeLibraryEdge) -> [WireRow] {
        edge.state.withLock { $0.rows.values.map { $0 } }.compactMap { entry in
            guard case .row(let row) = LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys) else { return nil }
            return row
        }
    }

    private func names(in edge: FakeLibraryEdge) -> Set<String> {
        let entries = edge.state.withLock { $0.rows.values.map { $0 } }
        return Set(entries.map { entry in
            switch LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys) {
            case .row(let row): row.name
            case .profileDirectory, .invalidProfileDirectory: "profiles"
            default: "unreadable"
            }
        })
    }

    private func directoryRow() throws -> (k: String, v: String) {
        let json = """
        {"format":4,"kind":"profiles","schema":1,"owner":"\(ownerID)",
         "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
          "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          "ownerProfile":"\(ownerID)",
          "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
         "profiles":{"\(ownerID)":\(entry(ownerID, role: "owner", key: "ERERERERERERERERERERERERERERERERERERERERERE=",
                                          age: "null", unknown: "allow", clock: 1)),
                     "\(kidID)":\(entry(kidID, role: "kid", key: "IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI=",
                                        age: "12", unknown: "block", clock: 10))}}
        """
        let source = Data(json.utf8)
        var compressed = [UInt8](repeating: 0, count: max(4096, source.count * 2))
        let written = source.withUnsafeBytes { bytes in
            compression_encode_buffer(&compressed, compressed.count, bytes.bindMemory(to: UInt8.self).baseAddress!,
                                      source.count, nil, COMPRESSION_ZLIB)
        }
        try #require(written > 0)
        return try LibraryWire.seal(Data([0]) + compressed.prefix(written), name: "profiles", keys: keys)
    }

    // The entry's members are the directory's wire shape; naming each keeps the fixture readable.
    // swiftlint:disable:next function_parameter_count
    private func entry(_ id: String, role: String, key: String, age: String, unknown: String, clock: Int) -> String {
        """
        {"id":"\(id)","role":"\(role)",
         "display":{"value":{"name":"\(role)"},"at":[\(clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":1,"key":"\(key)"},"at":[\(clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(age),"unknownRatings":"\(unknown)"},"at":[\(clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":false,"at":[\(clock),3,"a1b2c3d4e5f60718"]}}
        """
    }
}
