import DenKit
import Foundation
import Testing
@testable import Den

/// "More Like This" must be as deep as atlas can make it. `Discovery.items(for:)` hydrates only its first 8 ids by
/// default, so the row took eight neighbours however many were found — the same cap that once left every tag
/// row eight posters deep (`DiscoveryRowDepthTests`).
@MainActor
@Suite("More Like This is as deep as atlas")
struct DetailMoreLikeThisDepthTests {
    /// Hydrates every id as a titled poster item and offers no TMDB recommendations, so any row length beyond the
    /// TMDB list comes from the index.
    private struct IndexOnlyDiscovery: Discovery {
        func mediaItem(for id: MediaIdentifier) async -> MediaItem? {
            MediaItem(identifier: id, title: "T\(id.id.rawValue)", overview: "",
                      posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
        }
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ q: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ i: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ q: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
            let bundle = try await MockDiscovery().detail(id)
            return DetailBundle(detail: bundle.detail, credits: bundle.credits, related: [],
                                imdb: bundle.imdb, trailerKey: bundle.trailerKey)
        }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            try await MockDiscovery().person(id)
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    }

    /// atlas answering with far more neighbours than a shelf, as `/index/similar` does — its row runs to 200.
    private func neighbours() -> @Sendable (MediaIdentifier, Int) async -> [MediaIdentifier] {
        { seed, depth in
            (2...121).filter { $0 != seed.id.rawValue }.prefix(depth).map { MediaIdentifier($0, seed.mediaType) }
        }
    }

    @Test("the row takes every index neighbour, not the first eight")
    func rowIsNotCappedAtEight() async throws {
        let model = DetailModel(id: MediaIdentifier(1, .movie), discovery: IndexOnlyDiscovery(),
                                serverNeighbours: neighbours())
        await model.load()

        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        #expect(row.items.count > 8, "eight is the silent default of items(for:); atlas found \(DetailModel.neighbourDepth)")
        #expect(row.items.count <= DetailModel.neighbourDepth)
        #expect(Set(row.items.map(\.identifier)).count == row.items.count, "and each neighbour appears once")
    }

    /// Client parity with `/index/similar`: the endpoint's mixed fixture is the visible model row in precisely the
    /// order Atlas served it. `AddonClientSimilarTests` separately proves that the wire's `mixed` objects reach this
    /// closure as the same typed identifiers.
    @Test("the rendered model row is atlas’s mixed fixture, in atlas order")
    func rowMatchesAtlasFixture() async throws {
        let served = (2...41).map { id in
            MediaIdentifier(id, id.isMultiple(of: 2) ? .movie : .tv)
        }
        let model = DetailModel(
            id: MediaIdentifier(1, .movie),
            discovery: IndexOnlyDiscovery(),
            serverNeighbours: { _, depth in Array(served.prefix(depth)) }
        )
        await model.load()

        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        let visibility = RelatedRowVisibility { items, _ in items }
        #expect(visibility.items(for: row).map(\.identifier) == served)
    }

    @Test("visible first and later pages share the hide-watched and year gate")
    func visiblePagesShareOnePolicy() async {
        let defaults = UserDefaults(suiteName: "detail-visible-\(UUID())")!
        let preferences = UserPreferences(defaults: defaults)
        let library = LibraryModel(store: InMemoryLibraryStore())
        preferences.setHideWatched(true)
        preferences.setMinReleaseYear(2000)

        let watchedFirst = item(2, year: 2020)
        let oldFirst = item(3, year: 1990)
        let visibleFirst = item(4, year: 2020)
        let watchedLater = item(5, year: 2020)
        let oldLater = item(6, year: 1990)
        let visibleLater = item(7, year: 2020)
        await library.markWatched(watchedFirst.identifier)
        await library.markWatched(watchedLater.identifier)

        let visibility = RelatedRowVisibility { items, ignoringYearFloor in
            library.hidingWatched(preferences.visible(items, ignoringYearFloor: ignoringYearFloor),
                                  when: preferences.hideWatched)
        }
        let first = MediaRow(id: "more-like-this", title: "More Like This",
                             items: [watchedFirst, oldFirst, visibleFirst])

        #expect(visibility.items(for: first).map(\.identifier) == [visibleFirst.identifier])
        #expect(visibility.moreLikeThis([watchedLater, oldLater, visibleLater]).map(\.identifier)
            == [visibleLater.identifier])
    }

    private func item(_ id: Int, year: Int) -> MediaItem {
        let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: 1, day: 1))
        return MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                         posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: date)
    }
}
