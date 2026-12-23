import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// A restricted profile's TV search runs DenKit's shared `eligibleStream(_:approved:query:)`, as the iPhone does.
@MainActor
@Suite("SearchModel restricted search")
struct SearchModelEligibleTests {
    @Test("a Kid's search without atlas shows its approved matching title, and fails only when none matches")
    func kidSearchWithoutAtlasShowsApprovedTitle() async throws {
        let id = MediaIdentifier(990_401, .movie)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.addToWatchlist(MediaItem(identifier: id, title: "Approved Library Title", overview: "",
                                               posterPath: "/approved.jpg", backdropPath: nil, voteAverage: 0,
                                               releaseDate: nil))
        let resolver = PairedTitleMetadataResolver()
        let policy = PairedTitleMetadataResolver.Policy(maximumAge: 7, unknownRatings: .block)
        _ = resolver.activateKid(identity: "kid", policy: policy, approved: [id])
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let restricted = PolicyGatedDiscovery(
            base: NoAtlasDiscovery(),
            policy: AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block,
                                                       kidAudience: .child))
        )
        let model = SearchModel(
            discovery: restricted, preferences: UserPreferences(), library: library,
            approvedTitleIDs: { resolver.explicitlyAuthorizedIdentifiers() },
            resolveApprovedTitle: { _ in nil }
        )

        model.query = "Approved Library"
        await model.searchTask?.value
        if case .loaded(let items) = model.state {
            #expect(items.compactMap(\.mediaIdentifier) == [id])
        } else {
            Issue.record("the approved title must list without atlas: \(model.state)")
        }

        model.query = "Nothing Approved"
        await model.searchTask?.value
        if case .failed = model.state {} else { Issue.record("with no approved match the atlas failure shows") }
    }
}

/// A backend with no atlas installed: the restricted search lane answers that atlas is unavailable.
private struct NoAtlasDiscovery: Discovery {
    private let empty = EmptyDiscovery()
    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow,
                  page: Int) async throws -> Page<MediaItem> { try await empty.trending(mediaType, window, page: page) }
    func homeRows() async throws -> [MediaRow] { [] }
    func homeRecipeRows() async -> [MediaRow] { [] }
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        try await empty.movies(catalog, page: page)
    }
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
        try await empty.series(catalog, page: page)
    }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
    func search(_ query: String) async throws -> [SearchItem] { [] }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await empty.detail(id) }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        try await empty.person(id)
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    func eligibleSearchStream(_ query: String) -> AsyncThrowingStream<[SearchItem], Error> {
        AsyncThrowingStream { $0.finish(throwing: AtlasPresentationError.unavailable) }
    }
}
