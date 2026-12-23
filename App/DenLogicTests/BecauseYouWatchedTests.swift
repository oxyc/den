import DenKit
import Foundation
import Testing
@testable import Den

/// A canned reco tier for tests — returns preset recs per seed, honouring exclusions.
private struct StubReco: RecoProvider {
    let tier = RecoTier.tmdb
    let recs: [MediaIdentifier: [MediaItem]]
    func isAvailable() async -> Bool { true }
    func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>,
                         limit: Int) async throws -> [MediaItem] {
        (recs[seed] ?? []).filter { !excluding.contains($0.identifier) }
    }
}

/// V2-38 — per-seed "Because you watched X" Home rows.
@MainActor
@Suite("Because you watched")
struct BecauseYouWatchedTests {
    private func item(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                  posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }
    private func emptyStore() -> EpisodeProgressStore {
        EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
    }
    private func home(_ library: LibraryModel, _ recs: [MediaIdentifier: [MediaItem]]) -> HomeModel {
        HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(), library: library,
                  reco: RecoPipeline([StubReco(recs: recs)]), episodeProgress: emptyStore())
    }

    @Test("seeds are ordered by their latest of watched, reacted and added")
    func test_byRecency() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        var watched = LibraryRecord(id: MediaIdentifier(1, .movie), addedAt: t, title: "Watched", at: t)
        watched.watchedAt = t.addingTimeInterval(300)
        var loved = LibraryRecord(id: MediaIdentifier(2, .movie), addedAt: t, title: "Loved", at: t)
        loved.reaction = Stamped(.love, at: t.addingTimeInterval(200))
        let added = LibraryRecord(id: MediaIdentifier(3, .movie), addedAt: t.addingTimeInterval(400), title: "Added", at: t)
        let order = HomePersonalRows.byRecency([loved, watched, added]).map(\.id.id.rawValue)
        #expect(order == [3, 1, 2])
    }

    @Test("a watched seed yields a titled 'Because you watched X' row (AC1)")
    func test_home_becauseYouWatchedSeeds() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let seed = item(1, "Seed")
        await library.toggleWatched(seed)
        let model = home(library, [seed.identifier: [item(10, "A"), item(11, "B")]])
        await model.load()
        guard case .loaded(let rows) = model.state else { Issue.record("not loaded"); return }
        let byw = rows.first { $0.title == "Because you watched Seed" }
        #expect(byw?.items.map(\.identifier) == [item(10, "A").identifier, item(11, "B").identifier])
    }

    @Test("rows exclude seen and dedupe across each other (AC2)")
    func test_home_becauseYouWatchedDedupesAndExcludesSeen() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let seed1 = item(1, "One"), seed2 = item(2, "Two")
        await library.toggleWatched(seed1)
        await library.toggleWatched(seed2)
        let model = home(library, [seed1.identifier: [item(10, "X")],
                                   seed2.identifier: [item(10, "X"), seed1, item(11, "Y")]])
        await model.load()
        guard case .loaded(let rows) = model.state else { Issue.record("not loaded"); return }
        let items = rows.filter { $0.title.hasPrefix("Because you watched") }.flatMap { $0.items.map(\.identifier) }
        #expect(Set(items).count == items.count, "no duplicates across rows")
        #expect(!items.contains(seed1.identifier), "seen titles excluded")
    }

    @Test("no eligible seeds → no rows (AC3)")
    func test_home_becauseYouWatchedEmptyWhenNoHistory() async {
        let model = home(LibraryModel(store: InMemoryLibraryStore()), [:])
        await model.load()
        guard case .loaded(let rows) = model.state else { Issue.record("not loaded"); return }
        #expect(!rows.contains { $0.title.hasPrefix("Because you watched") })
    }
}
