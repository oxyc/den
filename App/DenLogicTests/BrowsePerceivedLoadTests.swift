import DenKit
import Foundation
import Testing
@testable import Den

/// UX-09 — the Movies/Series (Browse) tab paints every row HEADER immediately from local data, then each
/// row loads its posters on its own, in parallel and fail-soft. Modelled at the `BrowseModel` level: the
/// row-definition/loader split is the pure seam these assert against, no UI needed.
@MainActor
@Suite("Browse perceived-instant load (UX-09)")
struct BrowsePerceivedLoadTests {
    private func makeModel(_ discovery: any Discovery,
                           library: LibraryModel = LibraryModel(store: InMemoryLibraryStore())) -> BrowseModel {
        BrowseModel(kind: .movies, discovery: discovery, library: library, preferences: UserPreferences(),
                    episodeProgress: EpisodeProgressStore(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!))
    }

    private func defs(_ model: BrowseModel) -> [BrowseRowDef] {
        if case .loaded(let defs) = model.state { return defs } else { return [] }
    }

    // AC1 — the tab yields all row definitions (headers) without awaiting a single item loader.
    @Test("headers render before items are fetched (AC1)")
    func test_browse_rendersHeadersBeforeItems() async {
        let discovery = SpyDiscovery()
        let model = makeModel(discovery)
        await model.load()

        let rows = defs(model)
        #expect(rows.contains { $0.id == "popular" }, "Popular header is present on frame 1")
        #expect(rows.filter { $0.id.hasPrefix("genre-") }.count >= 1, "genre headers are present on frame 1")
        // The headers came from LOCAL data only: no genre item-loader ran while building them (the rows
        // fetch their posters later, on appear). Popular is probed separately as the whole-tab spine.
        #expect(discovery.genreDiscoverCalls == 0, "no genre posters fetched to paint headers")
    }

    // AC2 — each row's loader runs on its own; a throwing loader drops just that row, the others still fill.
    @Test("rows fill in independently and a failed row fails soft (AC2)")
    func test_browse_rowsFillInAndFailSoft() async {
        let discovery = SpyDiscovery()
        let model = makeModel(discovery)
        await model.load()

        let rows = defs(model)
        let genreRows = rows.filter { $0.id.hasPrefix("genre-") }
        #expect(genreRows.count >= 2, "need multiple genre rows to prove one failing doesn't sink the rest")

        // Make the FIRST genre row's loader throw; every other row must still resolve.
        let failing = genreRows[0]
        discovery.failGenreID = Int(failing.id.dropFirst("genre-".count))

        // Drive each row's loader as the per-row self-load does: independent, drop a thrower to an empty row.
        var byID: [String: [MediaItem]] = [:]
        for def in rows { byID[def.id] = (try? await def.loader(1)) ?? [] }

        #expect(byID[failing.id]?.isEmpty == true, "the throwing row yields nothing → it hides")
        #expect(byID["popular"]?.isEmpty == false, "Popular (before the failure) still fills")
        #expect(genreRows.dropFirst().allSatisfy { byID[$0.id]?.isEmpty == false },
                "every other genre row (after the failure) still fills")
    }
}

/// A `Discovery` that delegates to `MockDiscovery` but counts genre fetches and can make one genre id throw —
/// enough to prove headers don't fetch items (AC1) and one failing row fails soft (AC2).
private final class SpyDiscovery: Discovery, @unchecked Sendable {
    private let base = MockDiscovery()
    /// genre id whose `discover` throws (fail-soft probe); nil → all succeed.
    var failGenreID: Int?
    /// how many genre poster fetches ran (0 while only headers are built).
    private(set) var genreDiscoverCalls = 0

    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] {
        genreDiscoverCalls += 1
        if genreID == failGenreID { throw TMDBError.transport("mock genre failure") }
        return try await base.discover(genreID: genreID, mediaType: mediaType, page: page)
    }

    func homeRows() async throws -> [MediaRow] { try await base.homeRows() }
    func homeRecipeRows() async -> [MediaRow] { await base.homeRecipeRows() }
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        try await base.movies(catalog, page: page)
    }
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
        try await base.series(catalog, page: page)
    }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] {
        try await base.discover(query, page: page)
    }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] {
        try await base.recommendations(identifier, page: page)
    }
    func search(_ query: String) async throws -> [SearchItem] { try await base.search(query) }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await base.detail(id) }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        try await base.person(id)
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        try await base.episodes(seriesID: seriesID, season: season)
    }
}
