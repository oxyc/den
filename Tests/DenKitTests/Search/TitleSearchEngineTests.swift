import Foundation
import Testing
@testable import DenKit

/// The search every Apple client runs: TMDB's hits are shown as soon as TMDB answers, atlas's semantic hits join
/// them by name, and their posters arrive as their details land — nothing waits for the slowest request.
@Suite("Title search engine")
struct TitleSearchEngineTests {
    @Test("remote search shows TMDB's hits before a semantic hit's details land, then settles with its poster")
    func streamsBeforeDetails() async throws {
        let http = HeldDetails()
        let semantic = MediaItem(identifier: MediaIdentifier(700, .movie), title: "Quiet Vault", overview: "",
                                 posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        var engine = TitleSearchEngine(client: TMDBClient(httpClient: http, apiKey: "k"),
                                       atlasQuery: { _ in AtlasQueryAnswer(cards: [semantic], reading: nil) })
        engine.landingCoalesce = .zero
        var results = TitleSearchService(engine: engine).results("heist", scope: .all, access: .remote)
            .makeAsyncIterator()

        let first = try #require(try await results.next())
        #expect(first.map(\.tmdbID.rawValue) == [500], "TMDB's hit, shown while every detail request is held")
        #expect(http.detailsAnswered == 0)

        http.open()
        var last = first
        while let next = try await results.next() { last = next }
        #expect(last.map(\.tmdbID.rawValue) == [500, 700], "atlas's semantic hit joins below TMDB's")
        #expect(last.last?.posterPath == "/700.jpg", "with the poster its details carried")
    }

    @Test("a scope keeps one media type, and a person is never a title result")
    func scopeFiltersStream() async throws {
        let http = HeldDetails()
        http.open()
        let service = TitleSearchService(engine: TitleSearchEngine(client: TMDBClient(httpClient: http, apiKey: "k")))
        #expect(try await service.search("heist", scope: .series, access: .remote).isEmpty)
        #expect(try await service.search("heist", scope: .movies, access: .remote).map(\.tmdbID.rawValue) == [500])
    }
}

/// TMDB answering `/search/multi` at once (a movie and a person) and holding every title detail until `open()`.
private final class HeldDetails: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var answered = 0
    var detailsAnswered: Int { lock.withLock { answered } }

    func open() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { held = [] }
            return held
        }
        waiting.forEach { $0.resume() }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let json: String
        if url.path.contains("/search/multi") {
            json = """
            {"page":1,"total_pages":1,"results":[
              {"media_type":"movie","id":500,"title":"Heist Night","poster_path":"/500.jpg","genre_ids":[80],
               "release_date":"2001-01-01"},
              {"media_type":"person","id":42,"name":"Someone Else","known_for_department":"Acting"}
            ]}
            """
        } else if let id = Int(url.lastPathComponent) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isOpen { lock.unlock(); continuation.resume(); return }
                held.append(continuation)
                lock.unlock()
            }
            lock.withLock { answered += 1 }
            json = """
            {"id":\(id),"title":"Detail \(id)","overview":"o","vote_average":7,"genres":[],
             "poster_path":"/\(id).jpg","release_date":"2001-01-01"}
            """
        } else {
            json = "{}"
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }

    func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
}
