import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// A device's episode progress, kept like the app keeps it: per episode, the newer of a mark and an un-watch
/// wins; dismissals and series resets keep their latest time.
actor FakeEpisodes: EpisodeProgressSyncing {
    private(set) var states: [EpisodeState] = []
    private(set) var extras: [MediaIdentifier: TitleExtras] = [:]

    func set(_ state: EpisodeState) {
        states.removeAll { $0.series == state.series && $0.season == state.season && $0.episode == state.episode }
        states.append(state)
    }

    func set(_ extra: TitleExtras, for id: MediaIdentifier) { extras[id] = extra }

    func episodeStates() -> [EpisodeState] { states }
    func titleExtras() -> [MediaIdentifier: TitleExtras] { extras }
    /// No revision: every sync reads the states again.
    func revision() -> Int? { nil }
    func durableRevision() -> Int? { nil }

    func merge(episodes: [EpisodeState], extras incoming: [MediaIdentifier: TitleExtras]) -> Bool {
        var changed = false
        func latest(_ state: EpisodeState) -> Date { [state.progressAt, state.unwatchedAt].compactMap { $0 }.max() ?? .distantPast }
        for state in episodes {
            let current = states.first { $0.series == state.series && $0.season == state.season && $0.episode == state.episode }
            guard current.map({ latest(state) > latest($0) }) ?? true else { continue }
            set(state)
            changed = true
        }
        for (id, extra) in incoming {
            let current = extras[id] ?? TitleExtras()
            let merged = TitleExtras(dismissedAt: [current.dismissedAt, extra.dismissedAt].compactMap { $0 }.max(),
                                     episodesResetAt: [current.episodesResetAt, extra.episodesResetAt].compactMap { $0 }.max())
            if merged != current {
                extras[id] = merged
                changed = true
            }
        }
        return changed
    }
}

@Suite("Episode rows in the record log (P2)")
struct EpisodeSyncTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
    private let edge = FakeLibraryEdge()
    private let severance = MediaIdentifier(95396, .tv)
    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_789_000_000 + seconds) }

    private func device(_ id: String, episodes: FakeEpisodes) throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: InMemoryLibraryStore(), episodes: episodes, client: client, keys: keys,
                              device: id, statePath: ":memory:")
    }

    @Test("an episode watched on one TV, then un-watched on the other, ends un-watched on both")
    func test_watchThenUnwatch() async throws {
        let (onA, onB) = (FakeEpisodes(), FakeEpisodes())
        let (tvA, tvB) = (try device("aaaaaaaaaaaaaaaa", episodes: onA),
                          try device("bbbbbbbbbbbbbbbb", episodes: onB))
        await onA.set(EpisodeState(series: severance, season: 1, episode: 2, progress: 1, progressAt: at(10), seconds: 3000))
        await tvA.sync()
        await tvB.sync()
        #expect(await onB.states.first?.progress == 1)

        await onB.set(EpisodeState(series: severance, season: 1, episode: 2, unwatchedAt: at(20)))
        await tvB.sync()
        #expect(await tvB.episodeWritesAsked == 1)
        let written = try #require(await tvB.known.values.compactMap(\.row.document)
            .first { $0.name == "season:tv:95396:1" })
        #expect(written.body["episodes"]?.object?["2"]?.object?["cleared"] != .null)
        await tvA.sync()
        let onAState = try #require(await onA.states.first)
        #expect(onAState.progress == nil)
        #expect(onAState.unwatchedAt == at(20))
        let season = try #require(await tvA.known.values.compactMap(\.row.document)
            .first { $0.name == "season:tv:95396:1" })
        let projected = try SyncCore.episodeState(title: nil, season: season.json, episode: "2", now: at(30))
        #expect(!projected.watched && projected.resume == nil)
        #expect(projected.viewing == 1, "an un-watch starts a new viewing, so the old 100% can't outvote it")
    }

    @Test("a dismissal and a series reset travel for a title neither TV keeps a record of")
    func test_extrasWithoutRecord() async throws {
        let (onA, onB) = (FakeEpisodes(), FakeEpisodes())
        await onA.set(TitleExtras(dismissedAt: at(30), episodesResetAt: at(25)), for: severance)
        try await device("aaaaaaaaaaaaaaaa", episodes: onA).sync()
        try await device("bbbbbbbbbbbbbbbb", episodes: onB).sync()
        #expect(await onB.extras[severance] == TitleExtras(dismissedAt: at(30), episodesResetAt: at(25)))
    }

    @Test("playing a finished episode again starts a new viewing; an unchanged state keeps its stamp")
    func test_episodeViewing() throws {
        let finished = WireProgress(value: 1, at: WireStamp(t: TitleRow.milliseconds(at(10)), c: 0, d: "web1"), viewing: 0)
        let known = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 95396), season: 1, episode: 2, progress: finished)
        let replay = EpisodeState(series: severance, season: 1, episode: 2, progress: 0.1, progressAt: at(40))
        #expect(try EpisodeRow(state: replay, device: "tv1", known: known)?.progress.viewing == 1)
        let echo = try #require(EpisodeState(row: known))
        #expect(try EpisodeRow(state: echo, device: "tv1", known: known) == known)
        #expect(try EpisodeRow(state: EpisodeState(series: severance, season: 1, episode: 3), device: "tv1", known: nil) == nil)
    }

    @Test("canonical local edits fence historical writes and advance explicit unwatch viewings")
    func testCanonicalLocalEdit() throws {
        let watched = try #require(EpisodeRow(
            title: severance, season: 1, episode: 2, progress: 1,
            at: at(20), preservingNewer: false, device: "tv1", known: nil
        ))
        #expect(watched.progress.viewing == 0)
        #expect(EpisodeRow(
            title: severance, season: 1, episode: 2, progress: 0,
            at: at(10), preservingNewer: true, device: "phone1", known: watched
        ) == nil)
        let unwatched = try #require(EpisodeRow(
            title: severance, season: 1, episode: 2, progress: 0,
            at: at(30), preservingNewer: true, device: "phone1", known: watched
        ))
        #expect(unwatched.progress.viewing == 1)
        #expect(unwatched.progress.at.d == "phone1")
    }

    @Test("a film's episode — SIMKL lists them under an anime film — is never written, and one read is ignored")
    func test_filmEpisodes() throws {
        let film = MediaIdentifier(129, .movie)
        let watched = EpisodeState(series: film, season: 1, episode: 1, progress: 1, progressAt: at(10))
        #expect(try EpisodeRow(state: watched, device: "tv1", known: nil) == nil)
        let row = EpisodeRow(schema: 2, title: WireTitle(type: .movie, id: 129), season: 1, episode: 1,
                             progress: WireProgress(value: 1, at: WireStamp(t: 10, c: 0, d: "tv1"), viewing: 0))
        #expect(EpisodeState(row: row) == nil)
    }
}
