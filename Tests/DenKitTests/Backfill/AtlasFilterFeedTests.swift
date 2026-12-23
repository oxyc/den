import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `AtlasFilterFeed` — a genre/decade/country browse from atlas's filter, with TMDB discover behind it.
///
/// The failures worth a test are the quiet ones: a browse that goes empty because atlas is missing a route or a
/// kind, TMDB taking over at the wrong page (a repeat, or a hole in the scroll), and atlas being asked for a query
/// it would answer with titles that are not the selection's.
@Suite("AtlasFilterFeed")
struct AtlasFilterFeedTests {
    private let base = URL(string: "https://atlas.example")!

    /// The TMDB pages the feed fell back to, in order; each answers one card whose id is its page number.
    private final class TMDB: Sendable {
        private let asked = Mutex<[Int]>([])
        var pages: [Int] { asked.withLock { $0 } }
        var fallback: AtlasFilterFeed.Fallback {
            { [self] _, page in
                asked.withLock { $0.append(page) }
                return [MediaItem(identifier: MediaIdentifier(id: TMDBID(page), mediaType: .movie),
                                  title: "TMDB page \(page)", overview: "", posterPath: nil, backdropPath: nil,
                                  voteAverage: 0, releaseDate: nil, genreIDs: [])]
            }
        }
    }

    private static func page(_ ids: [Int], ignored: [String] = [], unavailable: [String]? = nil,
                             order: String = "abc") -> String {
        let titles = ids.map {
            #"{"type":"movie","id":\#($0),"title":"Atlas \#($0)","year":1984,"genreIds":[27],"primaryGenre":"Horror"}"#
        }
        let list = { (kinds: [String]) in kinds.map { "\"\($0)\"" }.joined(separator: ",") }
        let extra = unavailable.map { #","kindsUnavailable":[\#(list($0))]"# } ?? ""
        return #"{"titles":[\#(titles.joined(separator: ","))],"total":400,"order":"\#(order)","#
            + #""ignored":[\#(list(ignored))],"coverage":{}\#(extra)}"#
    }

    private let korean80s = DiscoverQuery(mediaType: .movie, originCountry: ["KR"], voteCountGte: 40,
                                          releaseDateGte: "1980-01-01", releaseDateLte: "1989-12-31")

    private func feed(_ mock: MockHTTPClient?, _ query: DiscoverQuery, _ tmdb: TMDB) -> AtlasFilterFeed {
        AtlasFilterFeed(query: query, atlas: mock.map { AtlasIndex(httpClient: $0, baseURL: base) },
                        fallback: tmdb.fallback)
    }

    @Test("atlas answers the browse: drawable cards, from the canonical address, a page at a time")
    func test_atlasAnswers() async throws {
        let mock = MockHTTPClient()
        mock.onSequence("/index/filter/movie/titles.json", [.json(Self.page([1, 2])), .json(Self.page([3]))])
        let tmdb = TMDB()
        let feed = feed(mock, korean80s, tmdb)
        let first = try await feed.page(1)
        #expect(first.map(\.title) == ["Atlas 1", "Atlas 2"])
        #expect(first[0].primaryGenre == "Horror")
        #expect(first[0].year == 1984)
        #expect(try await feed.page(2).map(\.title) == ["Atlas 3"])
        #expect(mock.requestedURLs == [
            "https://atlas.example/index/filter/movie/titles.json?sel=country:KR,decade:1980",
            "https://atlas.example/index/filter/movie/titles.json?sel=country:KR,decade:1980&skip=24",
        ])
        #expect(tmdb.pages.isEmpty)
    }

    @Test("an atlas without the filter routes hands the whole browse to TMDB from its first page")
    func test_missingRoutes() async throws {
        let mock = MockHTTPClient().on("/index/filter/", .status(404))
        let tmdb = TMDB()
        let feed = feed(mock, korean80s, tmdb)
        #expect(try await feed.page(1).map(\.title) == ["TMDB page 1"])
        #expect(try await feed.page(2).map(\.title) == ["TMDB page 2"])
        // Once TMDB has the browse, atlas is not asked again on every page.
        #expect(mock.requestCount == 1)
        #expect(tmdb.pages == [1, 2])
    }

    @Test("atlas failing mid-scroll hands over at TMDB's first page, so the scroll neither repeats nor skips")
    func test_failureMidScroll() async throws {
        let mock = MockHTTPClient()
        mock.onSequence("/index/filter/", [.json(Self.page([1])), .json(Self.page([2])), .status(503)])
        let tmdb = TMDB()
        let feed = feed(mock, korean80s, tmdb)
        _ = try await feed.page(1)
        _ = try await feed.page(2)
        #expect(try await feed.page(3).map(\.title) == ["TMDB page 1"])
        #expect(try await feed.page(4).map(\.title) == ["TMDB page 2"])
    }

    @Test("a selected kind atlas leaves out means its titles are not the selection's: TMDB answers")
    func test_ignoredKind() async throws {
        for body in [Self.page([1], ignored: ["decade"]), Self.page([1], unavailable: ["country"])] {
            let mock = MockHTTPClient().on("/index/filter/", .json(body))
            let tmdb = TMDB()
            #expect(try await feed(mock, korean80s, tmdb).page(1).map(\.title) == ["TMDB page 1"], "\(body)")
        }
        // A kind nobody selected is not a reason to leave atlas.
        let mock = MockHTTPClient().on("/index/filter/", .json(Self.page([1], ignored: ["rating"])))
        #expect(try await feed(mock, korean80s, TMDB()).page(1).map(\.title) == ["Atlas 1"])
    }

    @Test("an empty first page goes to TMDB; an empty later page is the end of the browse")
    func test_emptyPages() async throws {
        let empty = MockHTTPClient().on("/index/filter/", .json(Self.page([])))
        let tmdb = TMDB()
        #expect(try await feed(empty, korean80s, tmdb).page(1).map(\.title) == ["TMDB page 1"])

        let ends = MockHTTPClient()
        ends.onSequence("/index/filter/", [.json(Self.page([1])), .json(Self.page([]))])
        let later = TMDB()
        let feed = feed(ends, korean80s, later)
        _ = try await feed.page(1)
        #expect(try await feed.page(2).isEmpty)
        #expect(later.pages.isEmpty)
    }

    @Test("a query atlas cannot express, or no atlas at all, is TMDB's without asking atlas")
    func test_notAtlas() async throws {
        let mock = MockHTTPClient()
        let tmdb = TMDB()
        let keywords = DiscoverQuery(genres: [878], keywords: [4379])
        #expect(try await feed(mock, keywords, tmdb).page(1).map(\.title) == ["TMDB page 1"])
        #expect(mock.requestCount == 0)
        #expect(try await feed(nil, korean80s, tmdb).page(2).map(\.title) == ["TMDB page 2"])
    }

    /// Between pages 1 and 2 title 9 gained votes and moved to the top. Paging on at skip=24 of the new order would
    /// never show it; re-reading from the top finds it, and hands on only what page 1 did not.
    @Test("a moved order restarts from atlas's first page, skipping nothing and repeating nothing")
    func test_orderMoved() async throws {
        let mock = MockHTTPClient()
        mock.onSequence("/index/filter/", [
            .json(Self.page([1, 2], order: "v1")),
            .json(Self.page([3, 4], order: "v2")),          // skip=24, already the new order
            .json(Self.page([9, 1, 2], order: "v2")),       // skip=0 of the new order
            .json(Self.page([3, 4], order: "v2")),          // skip=24
        ])
        let tmdb = TMDB()
        let feed = feed(mock, korean80s, tmdb)
        #expect(try await feed.page(1).map(\.title) == ["Atlas 1", "Atlas 2"])
        #expect(try await feed.page(2).map(\.title) == ["Atlas 9"])
        #expect(try await feed.page(3).map(\.title) == ["Atlas 3", "Atlas 4"])
        let skips = mock.requestedURLs.map { $0.contains("skip=24") ? 24 : 0 }
        #expect(skips == [0, 24, 0, 24])
        #expect(tmdb.pages.isEmpty)
    }

    @Test("a recipe's own atlas form is what the feed asks for, and a recipe with none is TMDB's")
    func test_recipeItems() async throws {
        let mock = MockHTTPClient().on("/index/filter/", .json(Self.page([1])))
        let heist = try #require(RecipeCatalog.recipe(id: "heist"))
        let tmdb = TMDB()
        let atlas = AtlasIndex(httpClient: mock, baseURL: base)
        let feed = AtlasFilterFeed(query: heist.query, items: AtlasFilter.items(forRecipe: heist, mediaType: .movie),
                                   atlas: atlas, fallback: tmdb.fallback)
        #expect(try await feed.page(1).map(\.title) == ["Atlas 1"])
        #expect(mock.requestedURLs == ["https://atlas.example/index/filter/movie/titles.json?sel=subgenre:Heist"])

        let noir = try #require(RecipeCatalog.recipe(id: "nordic-noir"))
        let tmdbOnly = AtlasFilterFeed(query: noir.query, items: AtlasFilter.items(forRecipe: noir, mediaType: .movie),
                                       atlas: atlas, fallback: tmdb.fallback)
        #expect(try await tmdbOnly.page(1).map(\.title) == ["TMDB page 1"])
        #expect(mock.requestCount == 1)
    }

    @Test("a studio pages films and series together, distinguishes empty, and types unavailable atlas")
    func test_studioAllTypes() async throws {
        let mock = MockHTTPClient()
        mock.onSequence("/index/filter/all/titles.json", [.json(Self.page([1, 2])), .json(Self.page([]))])
        let studio = [AtlasFilterItem("studio", "q182950")]
        let feed = AtlasFilterFeed(allTypes: studio, atlas: AtlasIndex(httpClient: mock, baseURL: base))
        #expect(try await feed.page(1).map(\.title) == ["Atlas 1", "Atlas 2"])
        #expect(try await feed.page(2).isEmpty)
        #expect(mock.requestedURLs == [
            "https://atlas.example/index/filter/all/titles.json?sel=studio:Q182950",
            "https://atlas.example/index/filter/all/titles.json?sel=studio:Q182950&skip=24",
        ])
        await #expect(throws: AtlasFilterFeedError.atlasUnavailable) {
            _ = try await AtlasFilterFeed(allTypes: studio, atlas: nil).page(1)
        }
        let missing = MockHTTPClient().on("/index/filter/", .status(404))
        await #expect(throws: AtlasFilterFeedError.atlas(.http(404))) {
            _ = try await AtlasFilterFeed(
                allTypes: studio, atlas: AtlasIndex(httpClient: missing, baseURL: base)
            ).page(1)
        }
    }

    @Test("an exact policy-owned selection stays typed and never invents a provider fallback")
    func test_exactTypedSelection() async throws {
        let mock = MockHTTPClient().on("/index/filter/series/titles.json", .json(Self.page([1])))
        let items = [AtlasFilterItem("language", "sv"), AtlasFilterItem("decade", "1980")]
        let feed = AtlasFilterFeed(mediaType: .tv, items: items,
                                   atlas: AtlasIndex(httpClient: mock, baseURL: base))
        #expect(try await feed.page(1).map(\.title) == ["Atlas 1"])
        #expect(mock.requestedURLs == [
            "https://atlas.example/index/filter/series/titles.json?sel=decade:1980,language:sv",
        ])
        await #expect(throws: AtlasFilterFeedError.atlasUnavailable) {
            _ = try await AtlasFilterFeed(mediaType: .tv, items: items, atlas: nil).page(1)
        }
        await #expect(throws: AtlasFilterFeedError.selectionUnsupported([])) {
            _ = try await AtlasFilterFeed(
                mediaType: .tv, items: nil,
                atlas: AtlasIndex(httpClient: MockHTTPClient(), baseURL: base)
            ).page(1)
        }
    }

    @Test("asking for page 1 again starts over with atlas")
    func test_restart() async throws {
        let mock = MockHTTPClient()
        mock.onSequence("/index/filter/", [.status(503), .json(Self.page([1]))])
        let tmdb = TMDB()
        let feed = feed(mock, korean80s, tmdb)
        #expect(try await feed.page(1).map(\.title) == ["TMDB page 1"])
        #expect(try await feed.page(1).map(\.title) == ["Atlas 1"])
    }
}
