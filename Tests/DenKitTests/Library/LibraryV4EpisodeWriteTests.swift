import Foundation
import Testing
@testable import DenKit

/// Which local episode states become `apply_write` calls on a v4 library (den-spec wire/library-v4.md §8). The episode
/// store holds what the season documents said as well as what this TV did, so only a genuine local edit — stamped
/// later than anything its register holds — may cross into den-core, and only once.
@Suite("Library v4 episode writes on the TV")
struct LibraryV4EpisodeWriteTests: LibraryV4Testing {
    private let play: Double = 1_700_000_000_000

    /// Season 3 of a series as a tracker import left it: episode 1 imported with no play time at all, episode 2
    /// imported with one.
    private func importedSeason() throws -> LibraryDocument {
        try LibraryDocument(body: [
            "format": .number(4), "kind": .string("season"), "season": .number(3), "seasonReset": .null,
            "title": .object(["type": .string("tv"), "id": .number(Double(severance.id.rawValue))]),
            "episodes": .object([
                "1": .object(["imported": .bool(true), "plays": .object([:]), "cleared": .null]),
                "2": .object(["imported": .bool(true), "plays": .object(["0": .number(play)]), "cleared": .null]),
            ]),
        ])
    }

    private struct Library {
        let edge: FakeLibraryEdge
        let episodes: FakeEpisodes
        let tv: LibraryLog
    }

    /// A v4 library holding `importedSeason`, read by a TV whose episode store then holds both episodes.
    private func libraryWithImports(statePath: String = ":memory:") async throws -> Library {
        let edge = FakeLibraryEdge(missing: true)
        let episodes = FakeEpisodes()
        let tv = try log(edge, episodes: episodes, statePath: statePath)
        await tv.sync()
        inject(try LibraryWire.seal(.document(try importedSeason()), keys: keys, write: true), into: edge)
        await tv.sync()
        #expect(await episodes.states.filter { $0.season == 3 }.count == 2, "both imports reached the episode store")
        return Library(edge: edge, episodes: episodes, tv: tv)
    }

    @Test("an imported episode the season document holds, timeless or not, is never sent back as a write")
    func importsAreNotWrites() async throws {
        let library = try await libraryWithImports()
        let (edge, tv) = (library.edge, library.tv)
        let writes = edge.state.withLock(\.writes)
        await tv.sync()
        await tv.sync()
        #expect(await tv.episodeWritesAsked == 0)
        #expect(edge.state.withLock(\.writes) == writes)
    }

    @Test("a relaunch asks nothing about registers it already holds, nor about an edit den-core already declined")
    func relaunchAsksNothingNew() async throws {
        try await withLibraryLogFixture(prefix: "library-v4-episode-writes") { fixture in
            let library = try await libraryWithImports(statePath: fixture.statePath)
            let (edge, episodes, tv) = (library.edge, library.episodes, library.tv)
            fixture.observe(tv)
            // Marking an imported, already-watched episode watched again: den-core writes nothing for it.
            await episodes.set(EpisodeState(series: severance, season: 3, episode: 2, progress: 1,
                                            progressAt: Date(timeIntervalSince1970: (play + 60_000) / 1000)))
            await tv.sync()
            await tv.sync()
            #expect(await tv.episodeWritesAsked == 1)

            let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
            let relaunched = try fixture.log { path in
                try LibraryLog(store: InMemoryLibraryStore(), episodes: episodes, client: client, keys: keys,
                               device: device, statePath: path)
            }
            await relaunched.sync()
            #expect(await relaunched.episodeWritesAsked == 0)
        }
    }

    @Test("a genuine edit still writes, once")
    func genuineEditWrites() async throws {
        let library = try await libraryWithImports()
        let (episodes, tv) = (library.episodes, library.tv)
        await episodes.set(EpisodeState(series: severance, season: 3, episode: 4, progress: 0.5, progressAt: at(100),
                                        seconds: 1200))
        await tv.sync()
        #expect(await tv.episodeWritesAsked == 1)
        let season = try #require(await tv.known.values.compactMap { $0.row.document }
            .first { $0.name == "season:tv:95396:3" })
        #expect(season.body["episodes"]?.object?["4"]?.object?["progress"]?.object?["value"] == .number(0.5))
        await tv.sync()
        #expect(await tv.episodeWritesAsked == 1, "the register holds it now")
    }

    @Test("a write den-core refuses is not retried while the edit stays the same")
    func refusedWriteIsNotRetried() async throws {
        let library = try await libraryWithImports()
        let (episodes, tv) = (library.episodes, library.tv)
        await episodes.set(EpisodeState(series: severance, season: 3, episode: 5, progress: -0.5, progressAt: at(200)))
        await tv.sync()
        await tv.sync()
        #expect(await tv.episodeWritesAsked == 1)
        await episodes.set(EpisodeState(series: severance, season: 3, episode: 5, progress: 0.3, progressAt: at(300)))
        await tv.sync()
        #expect(await tv.episodeWritesAsked == 2, "a later edit is a new edit")
    }

    @Test("refusal diagnostics keep durable identity local and expose only closed classes")
    func refusalDiagnosticsAreBounded() async throws {
        let osEquivalent = CapturingSink()
        let ring = CapturingSink()
        let remoteEquivalent = CapturingSink()
        let logger = DenLog(sinks: [osEquivalent, ring, remoteEquivalent])
        let tv = try log(FakeLibraryEdge())
        let sentinels = [
            (key: "season:tv:987654321:42:77", at: Int64(1_789_123_456_789),
             diagnostic: UInt8(0)),
            (key: "title:movie:123456789:progress", at: Int64(1_789_987_654_321),
             diagnostic: UInt8(11)),
        ]

        for sentinel in sentinels {
            let write = LibraryLog.StagedWrite(
                op: "signed-capability-and-core-text", decided: sentinel.key, at: sentinel.at,
                diagnostic: sentinel.diagnostic
            )
            await tv.rememberDecided(sentinel.key, at: sentinel.at, write: write, refused: true, logger: logger)
        }
        logger.flush()

        for sink in [osEquivalent, ring, remoteEquivalent] {
            let output = sink.messages.joined(separator: "\n")
            #expect(output.contains("domain=episode operation=unknown outcome=core_refused"))
            #expect(output.contains("domain=film operation=progress outcome=core_refused"))
            for sentinel in sentinels {
                #expect(!output.contains(sentinel.key))
                #expect(!output.contains(String(sentinel.at)))
            }
            #expect(!output.contains("signed-capability-and-core-text"))
        }
        let report = DiagnosticsBundle.build(appVersion: "1", denKitVersion: "1", engine: "test",
                                             events: ring.all)
        #expect(report.contains("outcome=core_refused"))
        for sentinel in sentinels {
            #expect(!report.contains(sentinel.key))
            #expect(!report.contains(String(sentinel.at)))
            let stored = await tv.stateEntries(LibraryLog.decidedPrefix + sentinel.key)
            #expect(stored.count == 1)
            #expect(String(decoding: stored[0].value, as: UTF8.self) == String(sentinel.at))
        }
    }
}
