import DenKit
import Foundation
import Testing
@testable import Den

/// atlas's published store has carried no posters since #118, and every discovery surface hides a title without
/// one (`UserPreferences.isHidden`). Unhydrated, every atlas-backed row — the subgenre and mood rows, the
/// genre/decade/country browses, a studio's titles — filtered to nothing. `AtlasIndex` now fills the artwork in
/// through TMDB before any surface sees a page.
@MainActor
@Suite("atlas cards get their artwork")
struct AtlasArtworkTests {
    /// `/index/row/…` and `/index/filter/…` as live atlas answers them: three cards, every `posterPath` null.
    private final class BareCardServer: HTTPClient, @unchecked Sendable {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let later = url.query?.contains("skip=24") == true
            let cards = later ? [] : (1...3).map {
                #"{"type":"movie","id":\#($0),"title":"Card \#($0)","posterPath":null,"year":1984,"primaryGenre":"Horror","genreIds":[27]}"#
            }
            let body = #"{"titles":[\#(cards.joined(separator: ","))],"total":3,"order":"o","ignored":[]}"#
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    /// TMDB: films 1 and 2 hydrate with a poster (and no primary genre, as TMDB's items have none); film 3 does not.
    private struct PosterDiscovery: Discovery {
        func mediaItem(for id: MediaIdentifier) async -> MediaItem? {
            guard id.id.rawValue != 3 else { return nil }
            return MediaItem(identifier: id, title: "Hydrated \(id.id.rawValue)", overview: "", posterPath: "/h.jpg",
                             backdropPath: nil, voteAverage: 7, releaseDate: nil, genreIDs: [27])
        }
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ q: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ i: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ q: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle { throw URLError(.fileDoesNotExist) }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            throw URLError(.fileDoesNotExist)
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    }

    private let base = URL(string: "https://atlas.example")!

    private func preferences() -> UserPreferences {
        UserPreferences(defaults: UserDefaults(suiteName: "atlas-artwork-\(UUID().uuidString)")!)
    }

    @Test("a label row of bare cards is empty to discovery unhydrated, and full once hydrated")
    func labelRow() async throws {
        let prefs = preferences()
        let bare = AtlasIndex(httpClient: BareCardServer(), baseURL: base)
        let unhydrated = try await DiscoveryRowFactory.indexItems(
            atlas: bare, axis: "mood", label: "Feel-good", type: .movie)
        #expect(unhydrated.count == 3)
        #expect(prefs.visible(unhydrated).isEmpty, "the bug: every card lacks a poster, so the row hides itself")

        let discovery = PosterDiscovery()
        let atlas = AtlasIndex(httpClient: BareCardServer(), baseURL: base, artwork: { await discovery.withArtwork($0) })
        let row = try await DiscoveryRowFactory.indexItems(
            atlas: atlas, axis: "mood", label: "Feel-good", type: .movie)
        #expect(row.map(\.identifier) == [1, 2, 3].map { MediaIdentifier($0, .movie) }, "atlas's order is kept")
        let shown = prefs.visible(row)
        #expect(shown.map(\.title) == ["Hydrated 1", "Hydrated 2"], "a card TMDB can't hydrate stays out")
        #expect(shown.allSatisfy { $0.primaryGenre == "Horror" }, "the corpus's primary genre survives hydration")
    }

    @Test("a filter browse (genre, decade, country, studio) gets its artwork too")
    func filterFeed() async throws {
        let discovery = PosterDiscovery()
        let atlas = AtlasIndex(httpClient: BareCardServer(), baseURL: base, artwork: { await discovery.withArtwork($0) })
        let feed = AtlasFilterFeed(query: DiscoverQuery(mediaType: .movie, genres: [27]), atlas: atlas,
                                   fallback: { _, _ in [] })
        let page = try await feed.page(1)
        #expect(preferences().visible(page).map(\.title) == ["Hydrated 1", "Hydrated 2"])
    }
}
