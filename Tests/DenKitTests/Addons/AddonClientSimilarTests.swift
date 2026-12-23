import Foundation
import Testing
@testable import DenKit

/// `AddonClient.similar` — the More Like This row, asked of den-atlas and paged.
@Suite("AddonClient.similar")
struct AddonClientSimilarTests {
    private let base = URL(string: "https://atlas.example")!

    @Test("a series asks the series path, and the page travels as skip/limit")
    func test_seriesPathAndPage() async throws {
        let mock = MockHTTPClient().on("/index/similar/series/1438.json", .json(#"{"ids":[46648,1100],"total":200}"#))
        let answer = try await AddonClient(httpClient: mock, baseURL: base)
            .similar(MediaIdentifier(id: TMDBID(1438), mediaType: .tv), skip: 20, limit: 2)
        #expect(answer.ids == [MediaIdentifier(46648, .tv), MediaIdentifier(1100, .tv)])
        #expect(answer.total == 200)
        let url = try #require(mock.lastRequest?.url)
        #expect(url.path == "/index/similar/series/1438.json")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(items == [URLQueryItem(name: "skip", value: "20"), URLQueryItem(name: "limit", value: "2")])
    }

    @Test("a curated franchise keeps atlas's mixed seed-era-first member order")
    func test_franchise() async throws {
        let body = #"{"franchise":{"id":"beck","name":"Beck","confidence":0.56,"source":"jev"},"#
            + #""members":[{"type":"series","id":38148,"title":"Beck"},"#
            + #"{"type":"movie","id":270043,"title":"The Decoy Boy","year":1997},"#
            + #"{"type":"short","id":9,"title":"Unknown"}],"total":3}"#
        let mock = MockHTTPClient().on("/index/franchise/series/38148.json", .json(body))
        let answer = try #require(try await AddonClient(httpClient: mock, baseURL: base)
            .franchise(MediaIdentifier(38148, .tv)))
        #expect(answer.id == "beck")
        #expect(answer.name == "Beck")
        #expect(answer.members.map(\.identifier) == [MediaIdentifier(38148, .tv), MediaIdentifier(270043, .movie)])
        #expect(answer.members.last?.year == 1997)
    }

    @Test("an old store's null franchise is a normal absence")
    func test_noFranchise() async throws {
        let mock = MockHTTPClient().on("/index/franchise/movie/1.json",
                                     .json(#"{"franchise":null,"seed":{"type":"movie","id":1},"members":[],"total":0}"#))
        let answer = try await AddonClient(httpClient: mock, baseURL: base).franchise(MediaIdentifier(1, .movie))
        #expect(answer == nil)
    }

    /// Atlas parses a POSTed title's id as an integer and answers 400 to a whole body with a string id in it.
    @Test("labels name each title with a numeric id, as atlas parses it")
    func test_postedIdsAreNumbers() async throws {
        let mock = MockHTTPClient()
            .on("/index/labels.json", .json(#"{"labels":[null]}"#))
        let client = AddonClient(httpClient: mock, baseURL: base)
        let series = MediaIdentifier(id: TMDBID(1438), mediaType: .tv)
        _ = try await client.indexLabels(for: [series])
        let labels = try #require(mock.lastRequest?.httpBody)
        #expect(String(decoding: labels, as: UTF8.self).contains(#""id":1438"#))
    }

    /// An atlas from before paging answers only `ids`; the row it gave is then the whole row, so the caller
    /// stops scrolling instead of asking for a page that does not exist.
    @Test("a movie with no total in the answer reads the ids as the whole row")
    func test_movieWithoutTotal() async throws {
        let mock = MockHTTPClient().on("/index/similar/movie/339403.json", .json(#"{"ids":[1,2,3]}"#))
        let answer = try await AddonClient(httpClient: mock, baseURL: base)
            .similar(MediaIdentifier(id: TMDBID(339403), mediaType: .movie))
        #expect(answer.ids == [1, 2, 3].map { MediaIdentifier($0, .movie) })
        #expect(answer.total == 3)
    }

    /// atlas 0.60.0+ also sends the row with films and series together, which is the one shown; `ids`, the
    /// seed's type alone, is only the fallback for an older atlas.
    @Test("the mixed row is read over the single-type ids, with its own total")
    func test_mixedRowWins() async throws {
        let body = #"{"ids":[46648],"total":130,"mixed":[{"type":"series","id":46648},{"type":"movie","id":433501},"#
            + #"{"type":"short","id":7}],"mixedTotal":200}"#
        let mock = MockHTTPClient().on("/index/similar/series/1438.json", .json(body))
        let answer = try await AddonClient(httpClient: mock, baseURL: base)
            .similar(MediaIdentifier(id: TMDBID(1438), mediaType: .tv))
        #expect(answer.ids == [MediaIdentifier(46648, .tv), MediaIdentifier(433501, .movie)],
                "films and series in atlas's order; a type this app doesn't know is dropped")
        #expect(answer.total == 200)
    }

    @Test("a plain-http public address is refused before anything is sent; a LAN one is asked")
    func test_scheme() async throws {
        let mock = MockHTTPClient().on("/index/similar/", .json(#"{"ids":[]}"#))
        let title = MediaIdentifier(id: TMDBID(1), mediaType: .movie)
        await #expect(throws: AddonError.insecureScheme) {
            _ = try await AddonClient(httpClient: mock, baseURL: URL(string: "http://atlas.example")!).similar(title)
        }
        #expect(mock.requestCount == 0)
        _ = try await AddonClient(httpClient: mock, baseURL: URL(string: "http://192.168.1.20:8081")!).similar(title)
        #expect(mock.requestCount == 1)
    }

    @Test("an atlas error surfaces as the addon's status, not as an empty row")
    func test_httpError() async {
        let mock = MockHTTPClient().setFallback(.status(404))
        await #expect(throws: AddonError.http(404)) {
            _ = try await AddonClient(httpClient: mock, baseURL: base)
                .similar(MediaIdentifier(id: TMDBID(1), mediaType: .movie))
        }
    }
}
