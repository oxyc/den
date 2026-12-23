import Foundation
import Testing
@testable import Den
@testable import DenKit

/// Query fusion: TMDB /search/multi leads, and the semantic, addon and facet lanes fuse in around it deduped.
@MainActor
@Suite("Discovery search fusion")
struct DiscoverySearchFusionTests {
    private func discovery() -> TMDBDiscovery {
        TMDBDiscovery(client: TMDBClient(httpClient: StubTMDBHTTP(), apiKey: "k"))
    }

    // SEARCH-01 AC7 — a trailing "(YYYY)" is pulled into `year`; a bare year in the title is left alone.
    @Test("query hygiene extracts a trailing (year)")
    func test_queryHygiene_extractsTrailingYear() {
        #expect(TMDBDiscovery.normalizeQuery("Dune (2021)") == .init(text: "Dune", year: 2021))
        #expect(TMDBDiscovery.normalizeQuery("Fargo (1996)  ") == .init(text: "Fargo", year: 1996))
        // A bare year that's part of the title must NOT be treated as a filter.
        #expect(TMDBDiscovery.normalizeQuery("Blade Runner 2049") == .init(text: "Blade Runner 2049", year: nil))
        #expect(TMDBDiscovery.normalizeQuery("2001: A Space Odyssey") == .init(text: "2001: A Space Odyssey", year: nil))
        // Implausible parenthesised number: stripped from the text, but not a year.
        #expect(TMDBDiscovery.normalizeQuery("Thing (1234)") == .init(text: "Thing", year: nil))
    }

    /// TMDB's results lead with their own ids, deduped, and nothing else is appended without another lane.
    @Test func test_search_tmdbOnlyWithoutOtherLanes() async throws {
        let results = try await discovery().search("the matrix")
        #expect(results.first?.id == "movie-603", "the exact title leads")
        #expect(results.filter { $0.id == "movie-603" }.count == 1)
        #expect(results.contains { $0.id == "movie-604" })
    }

    /// FP-3 — semantic hits (query → the dataset addon's /embed → ANN over the corpus) are appended AFTER the
    /// title/TMDB matches, deduped: exact title matches lead, semantically-related titles follow. A descriptive
    /// query TMDB can't match is carried by the semantic tail.
    @Test func test_search_appendsSemanticHitsDeduped() async throws {
        var discovery = discovery()
        // The semantic source returns a unique id (157336) + one that overlaps the TMDB stub (604 → deduped).
        discovery.semanticSearch = { _ in [MediaIdentifier(157336, .movie), MediaIdentifier(604, .movie)] }
        let results = try await discovery.search("mind-bending space travel")
        #expect(results.contains { $0.id == "movie-603" }, "title/TMDB matches still lead")
        #expect(results.contains { $0.id == "movie-157336" }, "the unique semantic hit is appended")
        #expect(results.filter { $0.id == "movie-604" }.count == 1, "an overlapping semantic id is deduped")
    }

    /// No semantic source (no bge-m3 dataset addon / query embed) → search is TMDB only, unchanged.
    @Test func test_search_noSemanticSourceIsUnchanged() async throws {
        let results = try await discovery().search("the matrix")   // semanticSearch defaults nil
        #expect(results.contains { $0.id == "movie-603" })
        #expect(results.contains { $0.id == "movie-604" })
    }

    /// ADDON-03 — a searchable-catalog addon's hits fuse into results, deduped: a unique id is appended, an id
    /// overlapping TMDB is dropped. The exact title still leads. With no addon source search is unchanged
    /// (covered by the tests above, where `addonSearch` defaults nil).
    @Test func test_search_fusesAddonSearchDeduped() async throws {
        var discovery = discovery()
        discovery.addonSearch = { _ in [
            MediaItem(identifier: MediaIdentifier(77777, .movie), title: "Addon Only", overview: "",
                      posterPath: "/a.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil),
            MediaItem(identifier: MediaIdentifier(604, .movie), title: "The Matrix Reloaded", overview: "",
                      posterPath: "/r.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil),
        ] }
        let results = try await discovery.search("the matrix")
        #expect(results.first?.id == "movie-603", "the exact title still leads")
        #expect(results.contains { $0.id == "movie-77777" }, "the unique addon hit is fused in")
        #expect(results.filter { $0.id == "movie-604" }.count == 1, "an overlapping addon id is deduped")
    }

    /// The next keystroke's search replaces this one, and nobody reads it any more: its slow lanes stop rather
    /// than finishing requests whose answers are thrown away.
    @Test func test_searchStream_stopsItsLanesWhenNobodyReads() async throws {
        let stopped = FacetAsks()
        var discovery = discovery()
        discovery.semanticSearch = { _ in
            do { try await Task.sleep(for: .seconds(30)) } catch { stopped.record("cancelled") }
            return []
        }
        let firstPaint = AsyncStream<Void>.makeStream()
        let reader = Task {
            for try await _ in discovery.searchStream("mind-bending space travel") { firstPaint.continuation.yield() }
        }
        for await _ in firstPaint.stream { break }   // the TMDB lane painted; the semantic lane is waiting
        reader.cancel()
        let deadline = ContinuousClock.now + .seconds(5)
        while stopped.asked.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(stopped.asked == ["cancelled"], "the semantic lane was still running after its reader left")
    }

    /// Records which texts the facet lane was asked about.
    private final class FacetAsks: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        var asked: [String] { lock.withLock { texts } }
        func record(_ text: String) { lock.withLock { texts.append(text) } }
    }

    private func routed(_ reading: AtlasQueryAnswer.Reading?, lane: [MediaIdentifier],
                        contradicted: Set<MediaIdentifier> = [], asks: FacetAsks) -> TMDBDiscovery {
        var discovery = discovery()
        discovery.atlasQuery = { _ in AtlasQueryAnswer(cards: [], reading: reading, contradicted: contradicted) }
        discovery.facetFilter = { text in asks.record(text); return lane }
        return discovery
    }

    /// den-atlas#12 item 5 — atlas, not the device's word list, says a query names a facet: `hong kong action`
    /// is a country the device never knew, and its lane is atlas's facet filter.
    @Test func test_search_atlasReadingTakesTheFacetLane() async throws {
        let asks = FacetAsks()
        let discovery = routed(.init(country: "HK", leftover: "action"), lane: [MediaIdentifier(9461, .movie)], asks: asks)
        let results = try await discovery.search("hong kong action")
        #expect(asks.asked == ["hong kong action"])
        #expect(results.map(\.id) == ["movie-9461"], "the facet lane answers, not TMDB's title search")
    }

    /// `80s korean horror`: atlas reads both facets, and every title its lane holds contradicts one of them. The
    /// query falls through to general search over what the facets left.
    @Test func test_search_partialFacetFallsThrough() async throws {
        let asks = FacetAsks()
        let shining = MediaIdentifier(694, .movie)
        let discovery = routed(.init(country: "KR", decade: 1980, leftover: "horror"), lane: [shining],
                               contradicted: [shining], asks: asks)
        let results = try await discovery.search("80s korean horror")
        #expect(asks.asked == ["80s korean horror"])
        #expect(!results.contains { $0.id == "movie-694" }, "a near-miss is not an answer")
        #expect(results.contains { $0.id == "movie-603" }, "general search runs")
    }

    /// `the french connection` names France and a film: atlas contests the facet, and the facet lane is not asked.
    @Test func test_search_contestedFacetIsATitleSearch() async throws {
        let asks = FacetAsks()
        let discovery = routed(.init(country: "FR", contested: true, leftover: "the french connection"),
                               lane: [MediaIdentifier(1, .movie)], asks: asks)
        let results = try await discovery.search("the french connection")
        #expect(asks.asked.isEmpty)
        #expect(results.contains { $0.id == "movie-603" })
    }

    /// No atlas answer: no facet lane, whatever words the query holds.
    @Test func test_search_noAtlasNoFacetLane() async throws {
        let asks = FacetAsks()
        var discovery = discovery()
        discovery.facetFilter = { text in asks.record(text); return [MediaIdentifier(1, .movie)] }
        _ = try await discovery.search("korean horror")
        #expect(asks.asked.isEmpty)
    }

    /// A person-name query leads with the person card, then their notable films (popularity-ranked), so
    /// "brad pitt" surfaces his movies — not just a card to tap through.
    @Test func test_search_personQueryExpandsToFilms() async throws {
        let results = try await discovery().search("brad pitt")
        #expect(results.first?.id == "person-287", "the person card leads")
        #expect(results.contains { $0.id == "movie-550" })   // Fight Club
        #expect(results.contains { $0.id == "movie-807" })   // Se7en
        let fightClub = results.firstIndex { $0.id == "movie-550" }
        let seven = results.firstIndex { $0.id == "movie-807" }
        #expect(fightClub != nil && seven != nil && fightClub! < seven!, "films are popularity-ranked")
        // The high-popularity TV junk is filtered out despite out-popping the films.
        #expect(!results.contains { $0.id == "tv-1668" }, "1-episode 'Friends' guest spot excluded")
        #expect(!results.contains { $0.id == "tv-2224" }, "'Self' talk-show appearance excluded")
    }
}

/// Minimal TMDB stub: `/search/multi` → two movies; `/movie|/tv/{id}` → a detail for that id (so name-only
/// hits hydrate). Routes purely on the URL path.
private struct StubTMDBHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "query" }?.value ?? ""
        let json: String
        if url.path.contains("/combined_credits") {
            // Brad Pitt: real films (Fight Club out-pops Se7en) plus the high-popularity junk to filter —
            // a 1-episode "Friends" guest spot and a "Self" talk-show appearance.
            json = """
            {"cast":[
              {"media_type":"movie","id":550,"title":"Fight Club","popularity":80,"poster_path":"/f.jpg","character":"The Narrator"},
              {"media_type":"movie","id":807,"title":"Se7en","popularity":60,"poster_path":"/s.jpg","character":"Mills"},
              {"media_type":"tv","id":1668,"name":"Friends","popularity":300,"character":"Will Colbert","episode_count":1},
              {"media_type":"tv","id":2224,"name":"The Daily Show","popularity":250,"character":"Self"}
            ],"crew":[]}
            """
        } else if url.path.contains("/search/multi"), query.lowercased().contains("pitt") {
            json = #"{"page":1,"total_pages":1,"results":[{"media_type":"person","id":287,"name":"Brad Pitt"}]}"#
        } else if url.path.contains("/search/multi") {
            json = """
            {"page":1,"total_pages":1,"results":[
              {"media_type":"movie","id":603,"title":"The Matrix"},
              {"media_type":"movie","id":604,"title":"The Matrix Reloaded"}
            ]}
            """
        } else if let id = Int(url.lastPathComponent) {
            // Movies 603/604 belong to the Matrix collection (2344); others stand alone.
            let collection = [603, 604].contains(id) ? #","belongs_to_collection":{"id":2344}"# : ""
            json = """
            {"id":\(id),"title":"The Matrix","overview":"o","vote_average":8.2,"genres":[],
             "poster_path":"/m.jpg","release_date":"1999-03-30"\(collection)}
            """
        } else {
            json = "{}"
        }
        return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }
}
