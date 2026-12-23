import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

private struct NotFoundDiscovery: Discovery {
    func homeRows() async throws -> [MediaRow] { throw TMDBError.notFound }
    func homeRecipeRows() async -> [MediaRow] { [] }
    func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { throw TMDBError.notFound }
    func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { throw TMDBError.notFound }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { throw TMDBError.notFound }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { throw TMDBError.notFound }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] { throw TMDBError.notFound }
    func search(_ query: String) async throws -> [SearchItem] { throw TMDBError.notFound }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { throw TMDBError.notFound }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) { throw TMDBError.notFound }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { throw TMDBError.notFound }
}

private struct NotFoundHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await boundedData(for: request, maxBytes: .max)
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1",
                                          headerFields: ["Content-Type": "application/json"])!)
    }
}

/// A whole-screen list load that 404s means the list's endpoint didn't answer, not that a title is missing.
@MainActor
@Suite("tvOS list first-load failures")
struct ListFirstLoadFailureTests {
    private static let discoveryCopy = DenErrorCause.discoveryUnavailable.message(
        locale: Locale(identifier: UserPreferences.effectiveInterfaceLanguage().localeIdentifier))

    @Test("a 404 on Home's first load reads as the discovery service failing")
    func homeNotFound() async {
        let defaults = UserDefaults(suiteName: "home-\(UUID().uuidString)")!
        let model = HomeModel(discovery: NotFoundDiscovery(), preferences: UserPreferences(defaults: defaults))
        await model.load()
        guard case .failed(let message) = model.state else { Issue.record("expected .failed, got \(model.state)"); return }
        #expect(message == Self.discoveryCopy)
    }

    @Test("a 404 on the Browse spine probe reads as the discovery service failing")
    func browseNotFound() async {
        let defaults = UserDefaults(suiteName: "browse-\(UUID().uuidString)")!
        let model = BrowseModel(
            kind: .movies, discovery: NotFoundDiscovery(), library: LibraryModel(store: InMemoryLibraryStore()),
            preferences: UserPreferences(defaults: defaults),
            episodeProgress: EpisodeProgressStore(defaults: defaults))
        await model.load()
        await model.probeSpine()
        guard case .failed(let message) = model.state else { Issue.record("expected .failed, got \(model.state)"); return }
        #expect(message == Self.discoveryCopy)
    }

    @Test("a 404 from the studio catalog reads as the catalog service failing, never a missing TMDB title")
    func studioNotFound() async {
        let model = StudioModel(
            studio: AtlasStudio(id: "Q182950", name: "Studio Ghibli"),
            atlas: AtlasIndex(httpClient: NotFoundHTTP(), baseURL: URL(string: "https://atlas.example")!),
            admit: { $0 })
        await model.loadMore()
        guard case .failed(let message) = model.state else { Issue.record("expected .failed, got \(model.state)"); return }
        #expect(message != DenErrorCause.tmdbNotFound.message(
            locale: Locale(identifier: UserPreferences.effectiveInterfaceLanguage().localeIdentifier)))
        #expect(model.pageFailure?.message == message)
    }

    @Test("a 404 on a Search query reads as the discovery service failing")
    func searchNotFound() async {
        let model = SearchModel(discovery: NotFoundDiscovery(), preferences: UserPreferences(),
                                library: LibraryModel(store: InMemoryLibraryStore()))
        model.query = "missing"
        await model.searchTask?.value
        guard case .failed(let message) = model.state else { Issue.record("expected .failed, got \(model.state)"); return }
        #expect(message == Self.discoveryCopy)
    }
}
