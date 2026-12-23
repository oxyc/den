import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Detail fan picks")
struct DetailFanPicksTests {
    private final class AtlasServer: HTTPClient, @unchecked Sendable {
        let suggestions: [Int: String]
        private let lock = NSLock()
        private var requests: [(skip: Int, limit: Int)] = []
        init(suggestions: [Int: String]) { self.suggestions = suggestions }

        func recordedRequests() -> [(skip: Int, limit: Int)] {
            lock.withLock { requests }
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }
        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let body: String?
            switch url.path {
            case "/index/franchise/movie/1.json":
                body = #"{"franchise":{"id":"fixture","name":"Fixture"},"members":[{"type":"movie","id":2,"title":"Franchise"}],"total":1}"#
            case "/index/versions/movie/1.json":
                body = #"{"versions":[{"type":"movie","id":3,"title":"Version","kind":"remake"}],"total":1}"#
            case "/index/suggest/movie/1.json":
                let skip = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "skip" }?.value.flatMap(Int.init) ?? 0
                let limit = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 0
                lock.withLock { requests.append((skip, limit)) }
                body = suggestions[skip]
            default: body = nil
            }
            let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200,
                                           httpVersion: nil, headerFields: nil)!
            return (Data((body ?? "{}").utf8), response)
        }
        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    private struct DiscoveryStub: Discovery {
        func mediaItem(for id: MediaIdentifier) async -> MediaItem? { Self.item(id.id.rawValue) }
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
            .init(items: [], page: 1, totalPages: 1)
        }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
            .init(items: [], page: 1, totalPages: 1)
        }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ id: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ query: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
            let detail = MediaDetail(identifier: id, title: "Seed", overview: "", tagline: nil,
                                     posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil,
                                     genres: [], runtime: 100, status: nil, homepage: nil, seasons: [])
            return DetailBundle(detail: detail, credits: Credits(cast: [], crew: []), related: [],
                                imdb: nil, trailerKey: nil)
        }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            throw URLError(.fileDoesNotExist)
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }

        static func item(_ id: Int) -> MediaItem {
            MediaItem(identifier: MediaIdentifier(id, .movie), title: "Title \(id)", overview: "",
                      posterPath: "/\(id).jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
        }
    }

    private func model(suggestions: [Int: String], neighbours: [Int] = [4],
                       server suppliedServer: AtlasServer? = nil) -> DetailModel {
        let atlas = AtlasIndex(httpClient: suppliedServer ?? AtlasServer(suggestions: suggestions),
                               baseURL: URL(string: "https://atlas.example")!)
        return DetailModel(id: MediaIdentifier(1, .movie), discovery: DiscoveryStub(),
                           index: { IndexAccess(atlas: atlas) },
                           serverNeighbours: { _, depth in
                               Array(neighbours.prefix(depth)).map { MediaIdentifier($0, .movie) }
                           })
    }

    private func page(_ ids: [Int], total: Int) -> String {
        let titles = ids.map {
            #"{"type":"movie","id":\#($0),"title":"Title \#($0)","posterPath":"/\#($0).jpg"}"#
        }.joined(separator: ",")
        let mixed = ids.map { #"{"type":"movie","id":\#($0)}"# }.joined(separator: ",")
        return #"{"titles":[\#(titles)],"mixed":[\#(mixed)],"total":\#(total)}"#
    }

    @Test("fan picks sit directly below More Like This and drop every title shown above")
    func orderAndDeduplication() async throws {
        let blockedCards = (2...4).map { #"{"type":"movie","id":\#($0),"title":"Title \#($0)","posterPath":"/\#($0).jpg"}"# }
        let blockedMixed = (2...4).map { #"{"type":"movie","id":\#($0)}"# }
        let model = model(suggestions: [
            0: "{\"titles\":[\(blockedCards.joined(separator: ","))],\"mixed\":[\(blockedMixed.joined(separator: ","))],\"total\":4}",
            3: #"{"titles":[{"type":"movie","id":5,"title":"Title 5","posterPath":"/5.jpg"}],"mixed":[{"type":"movie","id":5}],"total":4}"#,
        ])
        await model.load()

        let ids = model.relatedRows.map(\.id)
        let moreLike = try #require(ids.firstIndex(of: "more-like-this"))
        #expect(ids.indices.contains(moreLike + 1))
        #expect(ids[moreLike + 1] == DetailModel.suggestionsRowID)
        let picks = try #require(model.relatedRows.first { $0.id == DetailModel.suggestionsRowID })
        #expect(picks.items.map(\.identifier) == [MediaIdentifier(5, .movie)])
    }

    @Test("an empty atlas answer produces no row")
    func emptyHidesRow() async {
        let model = model(suggestions: [0: #"{"titles":[],"mixed":[],"total":0}"#])
        await model.load()
        #expect(!model.relatedRows.contains { $0.id == DetailModel.suggestionsRowID })
    }

    @Test("a visibility-empty page advances until it finds cards the view can show")
    func visibilityEmptyPageAdvances() async throws {
        let model = model(suggestions: [
            0: #"{"titles":[{"type":"movie","id":5,"title":"Hidden","posterPath":"/5.jpg"}],"mixed":[{"type":"movie","id":5}],"total":2}"#,
            1: #"{"titles":[{"type":"movie","id":6,"title":"Visible","posterPath":"/6.jpg"}],"mixed":[{"type":"movie","id":6}],"total":2}"#,
        ])
        await model.load(suggestionAdmit: { $0.filter { $0.identifier.id.rawValue == 6 } })
        let picks = try #require(model.relatedRows.first { $0.id == DetailModel.suggestionsRowID })
        #expect(picks.items.map(\.identifier) == [MediaIdentifier(6, .movie)])
    }

    @Test("the initial row search skips filtered pages until a visible card")
    func initialSearchReachesVisiblePage() async throws {
        let suggestions = [
            0: page(Array(5...24), total: 200),
            20: page(Array(25...64), total: 200),
            60: page(Array(65...144), total: 200),
            140: page(Array(145...204), total: 200),
        ]
        let server = AtlasServer(suggestions: suggestions)
        let model = model(suggestions: suggestions, server: server)
        await model.load(suggestionAdmit: { $0.filter { $0.identifier.id.rawValue == 204 } })

        let picks = try #require(model.relatedRows.first { $0.id == DetailModel.suggestionsRowID })
        #expect(picks.items.map(\.identifier.id.rawValue) == [204])
        #expect(model.suggestionTail.skip == 200)
        #expect(server.recordedRequests().map(\.limit) == [20, 40, 80, 60])
    }

    @Test("an overfilled adaptive fetch is buffered for the next scroll page")
    func adaptiveFetchBuffersCards() async throws {
        let hidden = page(Array(5...24), total: 45)
        let visible = page(Array(25...49), total: 45)
        let suggestions = [0: hidden, 20: visible]
        let server = AtlasServer(suggestions: suggestions)
        let model = model(suggestions: suggestions, server: server)
        let admit: ([MediaItem]) -> [MediaItem] = { $0.filter { $0.identifier.id.rawValue >= 25 } }

        let first = try await model.nextSuggestions(admit: admit)
        let second = try await model.nextSuggestions(admit: admit)

        #expect(first.count == 20)
        #expect(second.map(\.identifier.id.rawValue) == Array(45...49))
        #expect(server.recordedRequests().map(\.limit) == [20, 25],
                "the second page must drain the buffer without another request")
    }

    @Test("independently paged More Like This and fan picks never overlap")
    func pagedRowsShareExclusionsInBothDirections() async throws {
        let model = model(suggestions: [
            0: page([44, 200], total: 4),
            2: page([45, 201], total: 4),
        ], neighbours: Array(4...84))
        await model.load()

        let firstPicks = try #require(model.relatedRows.first { $0.id == DetailModel.suggestionsRowID })
        #expect(firstPicks.items.map(\.identifier.id.rawValue) == [44, 200])

        let more = try await model.nextMoreLikeThis(rawPage: { _ in [] }, admit: { $0 })
        #expect(!more.contains { $0.identifier.id.rawValue == 44 },
                "a fan pick already on screen must not enter a later More Like This page")
        #expect(more.contains { $0.identifier.id.rawValue == 45 })

        let nextPicks = try await model.nextSuggestions(admit: { $0 })
        #expect(nextPicks.map(\.identifier.id.rawValue) == [201],
                "a card from a later More Like This page must not enter fan picks")
    }
}
