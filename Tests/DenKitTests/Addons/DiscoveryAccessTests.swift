import Foundation
import Testing
@testable import DenKit

/// A profile's discovery follows its content policy, not its role (`DiscoveryAccess`): a Kid lists only titles
/// den-atlas established eligibility for, an adult lists everything. Both Apple apps share the gate; the iPhone wires
/// one `AtlasPolicyScope` into its TMDB client and its Atlas index, as these tests do.
@Suite("Discovery access")
struct DiscoveryAccessTests {
    private let kid = AtlasAccessPolicy(maximumAge: 9, unknownRatings: .block, kidAudience: .child)

    private func tmdb(_ mock: MockHTTPClient, _ scope: AtlasPolicyScope) -> TMDBClient {
        TMDBClient(httpClient: mock, apiKey: { "k" }, discoveryPolicy: scope)
    }

    private func ids(_ items: [SearchItem]) -> [Int] {
        items.compactMap { $0.mediaIdentifier?.id.rawValue }
    }

    @Test("a Kid's policy, and any that refuses unrated titles, is eligible-only; an adult's lists everything")
    func accessFollowsPolicy() {
        #expect(DiscoveryAccess(kid) == .eligibleOnly)
        #expect(DiscoveryAccess(AtlasAccessPolicy(maximumAge: 15, unknownRatings: .allow, kidAudience: .childOrTeen))
            == .eligibleOnly)
        #expect(DiscoveryAccess(AtlasAccessPolicy(maximumAge: nil, unknownRatings: .block)) == .eligibleOnly,
                "a Visitor under an Owner policy that refuses unrated titles")
        #expect(DiscoveryAccess(.unrestricted) == .everything)
        #expect(DiscoveryAccess(AtlasAccessPolicy(maximumAge: 12, unknownRatings: .allow)) == .everything)
    }

    @Test("under a Kid's policy every TMDB title list answers empty and asks nothing; an adult's asks TMDB")
    func kidTitleListsAreWithheld() async throws {
        let mock = MockHTTPClient()
            .on("/search/multi", .ok(try Fixtures.data("tmdb/search_multi.json")))
            .setFallback(.ok(try Fixtures.data("tmdb/movie_popular.json")))
        let scope = AtlasPolicyScope(kid)
        let client = tmdb(mock, scope)
        let title = MediaIdentifier(550, .movie)

        #expect(client.withholdsTitleLists)
        #expect(try await client.trending(.movie).items.isEmpty)
        #expect(try await client.movies(.popular).items.isEmpty)
        #expect(try await client.series(.topRated).items.isEmpty)
        #expect(try await client.discover(DiscoverQuery(mediaType: .movie, genres: [16])).items.isEmpty)
        #expect(try await client.recommendations(title).items.isEmpty)
        #expect(try await client.similar(title).items.isEmpty)
        #expect(try await client.collection(10).items.isEmpty)
        #expect(try await client.filmography(TMDBID(287)).isEmpty)
        #expect(try await client.notableFilms(TMDBID(287)).isEmpty)
        #expect(try await client.searchMulti(query: "fight").items.isEmpty)
        #expect(try await client.searchMovies(query: "dune", year: 2021).items.isEmpty)
        #expect(try await client.searchSeries(query: "dune", year: 2021).items.isEmpty)
        #expect(mock.requestCount == 0, "no list carries maturity evidence, so none is asked for")

        // The same client, the next request: a profile switch needs no rebuild.
        scope.set(.unrestricted)
        #expect(!client.withholdsTitleLists)
        #expect(try await !client.trending(.movie).items.isEmpty)
        #expect(try await client.searchMulti(query: "fight").items.count == 3)
        #expect(mock.requestCount == 2)
    }

    @Test("a Kid's chosen title still opens, without the recommendations riding on its bundle")
    func kidTitleLookupsPass() async throws {
        var root = try #require(
            JSONSerialization.jsonObject(with: Fixtures.data("tmdb/movie_550.json")) as? [String: Any]
        )
        root["credits"] = try JSONSerialization.jsonObject(with: Fixtures.data("tmdb/movie_550_credits.json"))
        root["recommendations"] = try JSONSerialization.jsonObject(with: Fixtures.data("tmdb/movie_popular.json"))
        let mock = MockHTTPClient().on("/movie/550", .ok(try JSONSerialization.data(withJSONObject: root)))
        let scope = AtlasPolicyScope(kid)
        let client = tmdb(mock, scope)

        let kidBundle = try await client.fullDetail(MediaIdentifier(550, .movie))
        #expect(kidBundle.detail.title == "Fight Club")
        #expect(kidBundle.recommendations.items.isEmpty)

        scope.set(.unrestricted)
        let adultBundle = try await client.fullDetail(MediaIdentifier(550, .movie))
        #expect(!adultBundle.recommendations.items.isEmpty)
        #expect(Set(mock.requestedURLs).count == 1, "every profile shares the one cached detail request")
    }

    @Test("a Kid browses atlas's eligible titles and never TMDB discover; an adult's browse falls to TMDB")
    func kidBrowseIsAtlasOnly() async throws {
        let base = URL(string: "https://atlas.example")!
        let animation = DiscoverQuery(mediaType: .movie, genres: [16])
        let page = #"{"titles":[{"type":"movie","id":101,"title":"Bluey","year":2018,"genreIds":[16]}],"#
            + #""total":1,"order":"abc","ignored":[],"coverage":{}}"#
        let listing = MockHTTPClient().on("/index/filter/", .json(page))
        // An atlas without the filter routes: an adult's browse is TMDB discover's from its first page.
        let missing = MockHTTPClient()
            .on("/index/filter/", .status(404))
            .on("/discover/movie", .ok(try Fixtures.data("tmdb/movie_popular.json")))
        // The iPhone's session names the Kid's watch region on the policy it sets (`withRegion`).
        let scope = AtlasPolicyScope(kid.withRegion("FI"))
        func feed(_ mock: MockHTTPClient) -> AtlasFilterFeed {
            let client = tmdb(mock, scope)
            return AtlasFilterFeed(query: animation, atlas: AtlasIndex(httpClient: mock, baseURL: base, policy: scope)) {
                try await client.discover($0, page: $1).items
            }
        }

        #expect(try await feed(listing).page(1).map(\.tmdbID.rawValue) == [101])
        #expect(listing.requestedURLs.allSatisfy {
            $0.contains("maximumAge=9&unknownRatings=block&region=FI&kidAudience=child")
        }, "the Kid's policy and region, spelled as Den Web spells them")
        #expect(try await feed(missing).page(1).isEmpty)
        #expect(!missing.requestedURLs.contains { $0.contains("/discover/") }, "TMDB discover is never asked")

        scope.set(.unrestricted)
        #expect(try await !feed(missing).page(1).isEmpty)
        #expect(missing.requestedURLs.contains { $0.contains("/discover/") })
    }

    @Test("a Kid's search is atlas's eligible titles and never asks TMDB; an adult's includes TMDB's")
    func kidSearchIsEligibleOnly() async throws {
        let mock = MockHTTPClient()
            .on("/search/multi", .ok(try Fixtures.data("tmdb/search_multi.json")))
            .on("/movie/501", .json(#"{"id":501,"title":"Bluey","overview":"o","vote_average":7,"genres":[],"#
                                    + #""poster_path":"/501.jpg","release_date":"2018-10-01"}"#))
        let scope = AtlasPolicyScope(kid)
        var engine = TitleSearchEngine(client: tmdb(mock, scope))
        engine.landingCoalesce = .zero
        engine.atlasTitleSearch = { _ in [MediaIdentifier(501, .movie)] }
        engine.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: nil) }
        engine.facetFilter = { _ in [] }

        var kidResults: [SearchItem] = []
        for try await batch in engine.eligibleStream("bluey") { kidResults = batch }
        #expect(ids(kidResults) == [501])
        // A caller that ran the full engine for the Kid would still get nothing from TMDB, whatever it answered.
        _ = try? await engine.snapshots("fight").reduce(into: 0) { count, _ in count += 1 }
        #expect(!mock.requestedURLs.contains { $0.contains("/search/") })

        scope.set(.unrestricted)
        var adultResults: [SearchItem] = []
        for try await snapshot in engine.snapshots("fight club") { adultResults = snapshot.items }
        #expect(mock.requestedURLs.contains { $0.contains("/search/multi") })
        #expect(adultResults.contains { $0.mediaIdentifier?.id.rawValue == 550 })
    }

    private func media(_ id: Int, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    @Test("a Kid's search without atlas still finds its approved titles, and asks TMDB nothing")
    func kidSearchWithoutAtlasKeepsApprovedTitles() async throws {
        let mock = MockHTTPClient().setFallback(.ok(try Fixtures.data("tmdb/search_multi.json")))
        var engine = TitleSearchEngine(client: tmdb(mock, AtlasPolicyScope(kid)))
        engine.landingCoalesce = .zero
        let approved = [media(601, "Command Movie"), media(602, "Bluey")]

        var batches: [[SearchItem]] = []
        for try await batch in engine.eligibleStream("command", approved: approved) { batches.append(batch) }
        #expect(batches.map(ids) == [[601]], "only the approved title whose name matches")
        #expect(mock.requestCount == 0)

        // Nothing approved matches: the missing atlas is still the answer, as an error.
        await #expect(throws: AtlasPresentationError.self) {
            for try await _ in engine.eligibleStream("gerwig", approved: approved) {}
        }
    }

    @Test("a Kid's approved titles follow atlas's answer, once each, and stay when atlas fails")
    func kidApprovedTitlesFollowAtlas() async throws {
        let mock = MockHTTPClient()
            .on("/movie/601", .json(#"{"id":601,"title":"Command Movie","overview":"o","vote_average":7,"#
                                    + #""genres":[],"poster_path":"/601.jpg","release_date":"2018-10-01"}"#))
        var engine = TitleSearchEngine(client: tmdb(mock, AtlasPolicyScope(kid)))
        engine.landingCoalesce = .zero
        engine.atlasTitleSearch = { _ in [MediaIdentifier(601, .movie)] }
        engine.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: nil) }
        let approved = [media(601, "Command Movie"), media(603, "Command Two")]

        var answer: [SearchItem] = []
        for try await batch in engine.eligibleStream("command", approved: approved) { answer = batch }
        #expect(ids(answer) == [601, 603])

        engine.atlasQuery = { _ in throw URLError(.timedOut) }
        answer = []
        for try await batch in engine.eligibleStream("command", approved: approved) { answer = batch }
        #expect(ids(answer) == [601, 603], "atlas failing leaves the profile's own titles")
    }
}
