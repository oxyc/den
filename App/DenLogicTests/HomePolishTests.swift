import DenKit
import Foundation
import Testing
@testable import Den

private struct StubReco: RecoProvider {
    let tier = RecoTier.tmdb
    let recs: [MediaIdentifier: [MediaItem]]
    func isAvailable() async -> Bool { true }
    func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>, limit: Int) async throws -> [MediaItem] {
        (recs[seed] ?? []).filter { !excluding.contains($0.identifier) }
    }
}

private struct UnauthorizedDiscovery: Discovery {
    func homeRows() async throws -> [MediaRow] { throw TMDBError.unauthorized }
    func homeRecipeRows() async -> [MediaRow] { [] }
    func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { throw TMDBError.unauthorized }
    func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { throw TMDBError.unauthorized }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { throw TMDBError.unauthorized }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { throw TMDBError.unauthorized }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] { throw TMDBError.unauthorized }
    func search(_ query: String) async throws -> [SearchItem] { throw TMDBError.unauthorized }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { throw TMDBError.unauthorized }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) { throw TMDBError.unauthorized }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { throw TMDBError.unauthorized }
}

@MainActor
@Suite("Home polish")
struct HomePolishTests {
    private func item(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                  posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }
    private func emptyStore() -> EpisodeProgressStore {
        EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
    }

    @Test("BYW capped at 2 + YMAL deduped against BYW rows (AC1)")
    func test_home_recoRowsDeduped() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        // 3 loved seeds → only 2 BYW rows.
        for i in 1...3 { await library.react(item(i, "Seed\(i)"), .love) }
        let recs: [MediaIdentifier: [MediaItem]] = [
            MediaIdentifier(1, .movie): [item(10, "A")],
            MediaIdentifier(2, .movie): [item(11, "B")],
            MediaIdentifier(3, .movie): [item(12, "C")],
        ]
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(), library: library,
                              reco: RecoPipeline([StubReco(recs: recs)]), episodeProgress: emptyStore())
        await model.load()
        guard case .loaded(let rows) = model.state else { Issue.record("not loaded"); return }
        let byw = rows.filter { $0.title.hasPrefix("Because you watched") }
        #expect(byw.count <= 2, "BYW capped at 2; got \(byw.count)")
        let bywIDs = Set(byw.flatMap { $0.items.map(\.identifier) })
        let yml = rows.first { $0.id == "you-might-also-like" }
        #expect(yml?.items.contains { bywIDs.contains($0.identifier) } != true, "YMAL deduped vs BYW")
    }

    @Test("a missing/invalid TMDB key → empty state (Add-key CTA), not a re-failing error (AC3)")
    func test_emptyState_missingKeyCTA() async {
        let model = HomeModel(discovery: UnauthorizedDiscovery(), preferences: UserPreferences(),
                              library: LibraryModel(store: InMemoryLibraryStore()), reco: RecoPipeline([]),
                              episodeProgress: emptyStore())
        await model.load()
        guard case .empty = model.state else { Issue.record("expected .empty, got \(model.state)"); return }
    }

    @Test("a library refresh publishes new tracker watchlist content to an already-loaded Home")
    func test_homeRefreshesWatchlistAfterLaunchSync() async throws {
        let store = InMemoryLibraryStore()
        let library = LibraryModel(store: store)
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(), library: library,
                              reco: RecoPipeline([]), episodeProgress: emptyStore())
        await model.load()
        #expect(model.watchlistItems.isEmpty)
        let revision = library.contentRevision

        let remote = LibraryRecord(id: MediaIdentifier(50, .movie), status: .watchlist,
                                   addedAt: Date(), title: "New from tracker", posterPath: "/new.jpg", at: Date())
        try await store.upsert(remote)
        await library.refresh()
        #expect(library.contentRevision == revision + 1)

        // HomeView observes contentRevision and invokes this same rebuild.
        model.refilter()
        #expect(model.watchlistItems.map(\.title) == ["New from tracker"])
    }
}

/// Which row the billboard consumes. It used to be `rows.first`, which is positional: personalized rows
/// are inserted at index 0, so the hero was a personalized row for anyone with taste data and `trending`
/// only at cold start — leaving Trending as an ordinary shelf directly above a near-identical one.
@MainActor
@Suite("Home hero selection")
struct HomeHeroRowTests {
    private func row(_ id: String) -> MediaRow { MediaRow(id: id, title: id, items: []) }

    @Test("a personalized row is the hero when one exists")
    func test_prefersPersonalized() {
        let rows = [row("byw-movie-603"), row("trending"), row("new-releases")]
        #expect(HomeView.heroRow(from: rows)?.id == "byw-movie-603")
        #expect(HomeView.heroRow(from: [row("you-might-also-like"), row("trending")])?.id == "you-might-also-like")
    }

    @Test("cold start falls back to trending, then new releases — never to whatever landed first")
    func test_coldStartFallback() {
        #expect(HomeView.heroRow(from: [row("trending"), row("new-releases")])?.id == "trending")
        // /trending failed → the hero must still be a deliberate choice, not the next row along.
        #expect(HomeView.heroRow(from: [row("top-series"), row("new-releases")])?.id == "new-releases")
        // Nothing recognised: the first row is the last resort, not the rule.
        #expect(HomeView.heroRow(from: [row("top-series"), row("upcoming")])?.id == "top-series")
        #expect(HomeView.heroRow(from: [])  == nil)
    }

    @Test("the hero's row is never also rendered as a shelf")
    func test_heroIsNotRepeatedBelow() {
        let rows = [row("byw-movie-603"), row("trending"), row("new-releases")]
        let hero = HomeView.heroRow(from: rows)
        let shelves = rows.filter { $0.id != hero?.id }.map(\.id)
        #expect(shelves == ["trending", "new-releases"])
    }
}
