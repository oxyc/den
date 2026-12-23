import DenKit
import Foundation
import Testing
@testable import Den

/// Counts store reads, to prove refresh() does a single full-library scan (AUD-09 AC1).
private actor SpyStore: LibraryStore {
    private let inner = InMemoryLibraryStore()
    private(set) var allActiveCalls = 0
    private(set) var watchlistCalls = 0
    private(set) var continueCalls = 0
    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await inner.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await inner.upsert(item) }
    // Forwarded, not inherited: the protocol's default `commit` fails closed when there are events, so a
    // double that doesn't pass them to a store with a journal silently loses every action that carries
    // intent — which reads as the model dropping the write rather than as the double being out of date.
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try await inner.commit(item, events: events)
    }
    func trackerEvents() async throws -> [TrackerEvent] { try await inner.trackerEvents() }
    func allActive() async -> [LibraryRecord] { allActiveCalls += 1; return await inner.allActive() }
    func allIncludingTombstones() async -> [LibraryRecord] { await inner.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { watchlistCalls += 1; return await inner.watchlist() }
    func continueWatching() async -> [LibraryRecord] { continueCalls += 1; return await inner.continueWatching() }
    func resetCounts() { allActiveCalls = 0; watchlistCalls = 0; continueCalls = 0 }
    /// No revision, so every refresh reaches `allActive` and is counted.
    func revision() async -> Int? { nil }
    func durableRevision() async -> Int? { nil }
}

/// Holds either seedDisplay's initial lookup or commit's reconciliation lookup so the test can invalidate the
/// profile fence at the exact await boundary and prove no later store write occurs.
private actor FencedSeedStore: LibraryStore {
    private let blockedRead: Int
    private var reads = 0
    private var blocker: CheckedContinuation<Void, Never>?
    private var starter: CheckedContinuation<Void, Never>?
    private var didBlock = false
    private(set) var commits = 0

    init(blockedRead: Int) { self.blockedRead = blockedRead }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? {
        reads += 1
        if reads == blockedRead {
            didBlock = true
            starter?.resume()
            starter = nil
            await withCheckedContinuation { blocker = $0 }
        }
        return nil
    }

    func started() async {
        guard !didBlock else { return }
        await withCheckedContinuation { starter = $0 }
    }

    func open() {
        blocker?.resume()
        blocker = nil
    }

    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws { commits += 1 }
    func upsert(_ item: LibraryRecord) async throws { commits += 1 }
    func allActive() async -> [LibraryRecord] { [] }
    func allIncludingTombstones() async -> [LibraryRecord] { [] }
    func watchlist() async -> [LibraryRecord] { [] }
    func continueWatching() async -> [LibraryRecord] { [] }
    func revision() async -> Int? { nil }
    func durableRevision() async -> Int? { nil }
}

@MainActor
@Suite("Library / store efficiency")
struct LibraryEfficiencyTests {
    private func item(_ id: Int, _ type: MediaType = .movie) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, type), title: "T\(id)", overview: "",
                  posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    @Test("refresh() reads the library once and derives all three lists (AC1)")
    func test_library_refreshReadsOnce() async {
        let store = SpyStore()
        let model = LibraryModel(store: store)
        await model.toggleWatchlist(item(1))            // → watchlist
        await model.updateProgress(MediaIdentifier(2, .tv), to: 0.5)   // → in-progress
        await store.resetCounts()
        await model.refresh()
        #expect(await store.allActiveCalls == 1)
        #expect(await store.watchlistCalls == 0)
        #expect(await store.continueCalls == 0)
        #expect(model.watchlist.count == 1)
        #expect(model.continueWatching.count == 1)
    }

    // A movie played straight from Detail (never added to the library) must still show its poster + title
    // in Continue Watching — `seedDisplay` persists the display before the id-only progress write.
    @Test("a played movie keeps its poster/title in Continue Watching (seedDisplay)")
    func test_playedMovie_hasDisplayInContinueWatching() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let movie = item(550)                       // title "T550", poster "/p.jpg"
        await model.seedDisplay(movie)              // Detail seeds display on Play…
        await model.updateProgress(movie.identifier, to: 0.4)   // …then the player writes progress by id
        let card = model.continueWatching.first { $0.id == movie.identifier }
        #expect(card?.title == "T550")
        #expect(card?.posterPath == "/p.jpg")

        // Regression guard: the id-only progress write with no prior seed is titleless (the bug this fixes).
        let bare = LibraryModel(store: InMemoryLibraryStore())
        await bare.updateProgress(MediaIdentifier(660, .movie), to: 0.4)
        #expect(bare.continueWatching.first?.title == "")
    }

    @Test("seedDisplay drops a stale profile before both lookup and final commit", arguments: [1, 2])
    func seedDisplayProfileFence(blockedRead: Int) async {
        let store = FencedSeedStore(blockedRead: blockedRead)
        let model = LibraryModel(store: store)
        var allowed = true

        let pending = Task { @MainActor in
            await model.seedDisplay(item(550), canCommit: { allowed })
        }
        await store.started()
        allowed = false
        await store.open()
        await pending.value

        #expect(await store.commits == 0,
                "read \(blockedRead) completed after the switch and must not reach store.commit")
    }

    // A movie stores its absolute position so Continue Watching can show "N min left" like episodes do.
    @Test("updateProgress persists timeSeconds")
    func test_updateProgress_storesTimeSeconds() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let id = MediaIdentifier(700, .movie)
        await model.updateProgress(id, to: 0.5, timeSeconds: 1800)   // 30 min in, half done → ~30 min left
        #expect(model.continueWatching.first { $0.id == id }?.timeSeconds == 1800)
    }

    /// The shared episode store keeps a row per episode with no cap (#32: a cap cost resume points, and a
    /// series its place on Continue Watching, for a saving that rows no longer need).
    @Test("EpisodeProgressStore keeps every mark, finished or not")
    func test_episodeProgress_bounded() {
        var clock = Date(timeIntervalSince1970: 0)
        let store = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                                         now: { clock += 1; return clock })
        let series = MediaIdentifier(1, .tv)
        for episode in 1...520 { store.record(series: series, season: 1, episode: episode, fraction: 1.0) }
        #expect(store.marks.count == 520)
        #expect(store.isWatched(series: series, season: 1, episode: 1), "the oldest is still watched")
        #expect(store.fraction(series: series, season: 1, episode: 520) == 1, "and the newest is untouched")

        let unfinished = EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                                              now: { clock += 1; return clock })
        for episode in 1...520 { unfinished.record(series: series, season: 1, episode: episode, fraction: 0.5) }
        #expect(unfinished.fraction(series: series, season: 1, episode: 1) == 0.5, "the oldest is still resumable")
        #expect(unfinished.marks.count == 520)
    }
}
