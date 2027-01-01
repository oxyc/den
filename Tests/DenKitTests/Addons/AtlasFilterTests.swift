import Foundation
import Testing
@testable import DenKit

/// `AtlasFilter` — the canonical `/index/filter/…/titles.json` address, and which `/discover` browse queries have a
/// form in atlas's filter at all.
///
/// The address is atlas's cache key: spelled any other way it is still answered, but privately for a minute
/// instead of shared for an hour, so a drift here is invisible except as a slower app. atlas's own fixture pins the
/// spelling; it is copied verbatim from den-atlas `tests/fixtures/facets-canonical.json`.
@Suite("AtlasFilter")
struct AtlasFilterTests {
    private struct Fixture: Decodable {
        struct Case: Decodable { let url: String; let canonical: String }
        let cases: [Case]
        let refused: [String]
    }

    /// A fixture address read as atlas reads one — the first of each parameter, `+` a space in `sel` — and spelled
    /// again by the builder. nil where the address is refused; `.skipped` for the `values/` typeahead, which the TV
    /// never asks.
    private enum Built: Equatable { case query(String), refused, skipped }

    private func build(_ address: String) -> Built {
        let parts = address.split(separator: "?", maxSplits: 1).map(String.init)
        let titles = parts[0].hasSuffix("/titles.json")
        guard titles || parts[0].hasSuffix("/counts.json") else { return .skipped }
        let params = Self.params(parts.count > 1 ? parts[1] : "")
        guard let items = Self.items(params["sel"] ?? "") else { return .refused }
        // `counts.json` takes no `skip`/`limit`; atlas ignores them there.
        guard let paging = Self.paging(titles ? params : [:]),
              let query = AtlasFilter.titlesQuery(items: items, skip: paging.skip, limit: paging.limit)
        else { return .refused }
        return .query(query)
    }

    /// `skip` and `limit` as numbers; nil where one is not a number.
    private static func paging(_ params: [String: String]) -> (skip: Int, limit: Int?)? {
        var numbers: [Int?] = []
        for name in ["skip", "limit"] {
            guard let value = params[name] else { numbers.append(nil); continue }
            guard let number = Int(value) else { return nil }
            numbers.append(number)
        }
        return (numbers[0] ?? 0, numbers[1])
    }

    /// The first of each parameter, as atlas reads a query.
    private static func params(_ query: String) -> [String: String] {
        var params: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if params[kv[0]] == nil { params[kv[0]] = kv.count > 1 ? kv[1] : "" }
        }
        return params
    }

    /// A raw `sel` as items — `+` a space, then percent escapes; nil for an item with no `:`.
    private static func items(_ raw: String) -> [AtlasFilterItem]? {
        let sel = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
        var items: [AtlasFilterItem] = []
        for item in sel.split(separator: ",").map(String.init) {
            let exclude = item.hasPrefix("-")
            let body = exclude ? String(item.dropFirst()) : item
            guard let colon = body.firstIndex(of: ":") else { return nil }
            items.append(AtlasFilterItem(String(body[..<colon]), String(body[body.index(after: colon)...]),
                                         exclude: exclude))
        }
        return items
    }

    private func fixture() throws -> Fixture {
        try Fixtures.decode(from: "atlas/facets-canonical.json")
    }

    @Test("every fixture address is spelled the way atlas answers it")
    func test_canonicalFixture() throws {
        var checked = 0
        for pair in try fixture().cases {
            let expected = pair.canonical.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            switch build(pair.url) {
            case .skipped: continue
            case .refused: Issue.record("refused \(pair.url), atlas answers it as \(pair.canonical)")
            case .query(let query):
                // `counts.json` takes no `skip`/`limit`, so its canonical query is the `sel` alone — which is the
                // titles query at the default page, spelled by the same rules.
                #expect(query == expected, "\(pair.url)")
            }
            checked += 1
        }
        #expect(checked == 26)
    }

    @Test("every address atlas refuses is refused here, before a request")
    func test_refusedFixture() throws {
        var checked = 0
        for address in try fixture().refused {
            let built = build(address)
            guard built != .skipped else { continue }
            #expect(built == .refused, "\(address)")
            checked += 1
        }
        #expect(checked == 6)
    }

    @Test("values OR-ed in one item are normalised, sorted and counted one by one")
    func test_valueGroups() {
        let query = { (kind: String, id: String) in AtlasFilter.titlesQuery(items: [AtlasFilterItem(kind, id)]) }
        #expect(query("decade", "1995|1980") == "sel=decade:1980%7C1990")
        #expect(query("decade", "1991|1999") == "sel=decade:1990")
        #expect(query("character", "Mickey Mouse|donald-duck") == "sel=character:donald-duck%7Cmickey-mouse")
        #expect(query("subgenre", "Heist|Campy/Cult") == "sel=subgenre:Campy%2FCult%7CHeist")
        for (kind, id) in [("country", "|FR"), ("genre", "18|action"), ("like", "550|680"),
                           ("structure", "single-day|nonlinear")] {
            #expect(query(kind, id) == nil, "\(kind):\(id)")
        }
        #expect(query("genre", (1...16).map(String.init).joined(separator: "|")) != nil)
        #expect(query("genre", (1...17).map(String.init).joined(separator: "|")) == nil)
    }

    @Test("a genre, decade or country browse is atlas's; the TV's pure facet browse maps whole")
    func test_expressibleQueries() {
        let genre = DiscoverQuery(mediaType: .movie, genres: [28], primaryGenre: 28, voteCountGte: 50)
        #expect(AtlasFilter.items(for: genre) == [AtlasFilterItem("genre", "28")])

        let decade = DiscoverQuery(mediaType: .tv, voteCountGte: 50,
                                   releaseDateGte: "1980-01-01", releaseDateLte: "1989-12-31")
        #expect(AtlasFilter.items(for: decade) == [AtlasFilterItem("decade", "1980")])

        // "80s korean series": the non-fiction genres a series browse drops become exclusions, not a refusal.
        let facet = FacetQuery.parse("80s korean series").discoverQuery()
        #expect(facet.flatMap(AtlasFilter.items(for:)) == [
            AtlasFilterItem("genre", "10763", exclude: true), AtlasFilterItem("genre", "10767", exclude: true),
            AtlasFilterItem("genre", "10764", exclude: true),
            AtlasFilterItem("country", "KR"), AtlasFilterItem("decade", "1980"),
        ])

        let french = DiscoverQuery(originalLanguage: "fr", originCountry: ["FR"], voteCountGte: 60)
        #expect(AtlasFilter.items(for: french) == [AtlasFilterItem("language", "fr"), AtlasFilterItem("country", "FR")])
    }

    /// Den Web's `recipeParts` cases (den-edge `web/src/lib/facetCounts.test.ts`): the same recipe must reach atlas as
    /// the same `sel` from both clients, or each warms its own cache entry and the two rows differ.
    @Test("a recipe is atlas's subgenre where there is one, its genres/language/country otherwise, as Den Web sends it")
    func test_recipeItems() throws {
        func items(_ id: String, _ type: MediaType) throws -> [AtlasFilterItem]? {
            AtlasFilter.items(forRecipe: try #require(RecipeCatalog.recipe(id: id)), mediaType: type)
        }
        #expect(try items("heist", .movie) == [AtlasFilterItem("subgenre", "Heist")])
        #expect(try items("romantic-comedy", .movie) == [AtlasFilterItem("subgenre", "Romantic Comedy")])
        #expect(try items("post-apocalyptic", .tv) == [AtlasFilterItem("subgenre", "Dystopian/Post-Apocalyptic")])
        #expect(try items("k-drama", .tv) == [AtlasFilterItem("genre", "18"), AtlasFilterItem("language", "ko"),
                                              AtlasFilterItem("country", "KR")])
        #expect(try items("french-cinema", .movie) == [AtlasFilterItem("language", "fr"),
                                                       AtlasFilterItem("country", "FR")])
        for id in ["nordic-noir", "korean-thriller", "latin-american", "pure-drama"] {
            #expect(try items(id, .movie) == nil, "\(id)")
        }
        // Every recipe is either mapped or one of those four: none falls through by accident.
        let unmapped = RecipeCatalog.all.filter {
            AtlasFilter.items(forRecipe: $0, mediaType: $0.query.mediaType) == nil
        }
        #expect(unmapped.map(\.id).sorted() == ["korean-thriller", "latin-american", "nordic-noir", "pure-drama"])
        let sel = AtlasFilter.titlesQuery(items: try #require(try items("historical-drama", .movie)))
        #expect(sel == "sel=subgenre:Historical%2FPeriod%20Drama")
    }

    @Test("what atlas cannot express stays on TMDB")
    func test_inexpressibleQueries() {
        let refused: [(String, DiscoverQuery)] = [
            ("keywords", DiscoverQuery(genres: [878], keywords: [4379])),
            ("OR-ed genres", DiscoverQuery(genres: [80, 53], genreJoin: .or)),
            ("several languages", DiscoverQuery(originalLanguage: "es|pt")),
            ("several countries", DiscoverQuery(originCountry: ["SE", "NO"])),
            ("a service", DiscoverQuery(genres: [18], watchProviders: [8], monetization: ["flatrate"])),
            ("a sort by rating", DiscoverQuery(voteCountGte: 300, sortBy: "vote_average.desc")),
            ("a recency floor", DiscoverQuery(genres: [18], releaseDateGte: "2005-01-01")),
            ("a decade clipped by the floor",
             DiscoverQuery(releaseDateGte: "1985-01-01", releaseDateLte: "1989-12-31")),
            ("nothing to select on", DiscoverQuery(withoutGenres: [10763])),
        ]
        for (why, query) in refused {
            #expect(AtlasFilter.items(for: query) == nil, "\(why)")
        }
    }
}
