import Foundation
import Testing
@testable import DenKit

/// DT-I — the lane router, the pure-facet browse parser, and the lane merge.
///
/// Both the reading and the filter are atlas's (`/index/query.json`, `/index/facets.json`); the device keeps
/// `FacetQuery` only for the browse it decides on as the words are typed.
@Suite("Facet search (DT-I)")
struct FacetSearchTests {
    private func id(_ n: Int, _ type: MediaType = .movie) -> MediaIdentifier { MediaIdentifier(n, type) }

    @Test("atlas's reading routes a query: a country, decade or year it reads uncontested is the facet lane")
    func test_route() {
        let reading = { (r: AtlasQueryAnswer.Reading) in AtlasQueryAnswer(cards: [], reading: r) }
        // Words the device's table never knew: Hong Kong, Finland, a year.
        let hongKong = AtlasQueryAnswer.Reading(country: "HK", leftover: "action")
        #expect(SearchLane.route("hong kong action", answer: reading(hongKong)) == .facet(hongKong))
        let recent = AtlasQueryAnswer.Reading(yearMin: 2021, leftover: "thrillers")
        #expect(SearchLane.route("recent thrillers", answer: reading(recent)) == .facet(recent))
        // A title of the same name contests the reading: the title's search leads.
        let connection = AtlasQueryAnswer.Reading(country: "FR", contested: true, leftover: "the french connection")
        #expect(SearchLane.route("the french connection", answer: reading(connection))
                == .general("the french connection"))
        // A type alone, nothing named, no reading, no atlas: general search over the whole query.
        #expect(SearchLane.route("batman movies", answer: reading(.init(mediaType: .movie, leftover: "batman")))
                == .general("batman movies"))
        #expect(SearchLane.route("heat", answer: reading(.init(leftover: "heat"))) == .general("heat"))
        #expect(SearchLane.route("heat", answer: AtlasQueryAnswer(cards: [], reading: nil)) == .general("heat"))
        #expect(SearchLane.route("korean movies", answer: nil) == .general("korean movies"))
    }

    @Test("the facet lane drops what atlas says contradicts the facet; nothing left falls through to the rest")
    func test_partialMatch() {
        // den-atlas#76 answers `80s korean horror` with The Shining, The Terminator and Aliens: each matches one
        // of the two facets.
        let answer = AtlasQueryAnswer(cards: [], reading: .init(country: "KR", decade: 1980, leftover: "horror"),
                                      contradicted: [id(694), id(218)])
        #expect(SearchLane.facetTitles([id(694), id(218)], answer: answer).isEmpty)
        #expect(SearchLane.facetTitles([id(694), id(1), id(218), id(2, .tv)], answer: answer) == [id(1), id(2, .tv)])
        #expect(SearchLane.fallThrough("80s korean horror", reading: answer.reading!) == .general("horror"))
        // A facet that took every word falls through to the whole query.
        #expect(SearchLane.fallThrough("hong kong", reading: .init(country: "HK")) == .general("hong kong"))
        // Without an answer the lane is atlas's facet filter as it came.
        #expect(SearchLane.facetTitles([id(1)], answer: nil) == [id(1)])
    }
    @Test("query parse: hard facets vs semantic leftover; demonyms → country (Spanish ≠ Mexican)")
    func test_parse() {
        let a = FacetQuery.parse("spanish series")
        #expect(a.country == "ES" && a.mediaType == .tv && a.leftover.isEmpty && a.hasFacet)

        let b = FacetQuery.parse("80s korean horror")
        #expect(b.decade == 1980 && b.country == "KR" && b.leftover == "horror")

        let c = FacetQuery.parse("spanish series about a heist")
        #expect(c.country == "ES" && c.mediaType == .tv && c.leftover == "about a heist")

        let d = FacetQuery.parse("Money Heist")             // a title — no facet, all leftover
        #expect(!d.hasFacet && d.leftover == "money heist")

        // "english"/"american" are language/nationality words, not strong country facets — they must NOT force a
        // GB/US-origin-only browse (that silently drops US/AU/etc.); they stay leftover for the semantic lane.
        let e = FacetQuery.parse("english horror")
        #expect(e.country == nil && e.leftover.contains("english"))
    }

    @Test("merge: exact titles lead, then facet, then semantic; deduped")
    func test_merge() {
        func id(_ n: Int) -> MediaIdentifier { MediaIdentifier(n, .movie) }
        let merged = SearchMerge.merge(titles: [id(1), id(2)], facet: [id(2), id(3)], semantic: [id(3), id(4)])
        #expect(merged == [id(1), id(2), id(3), id(4)])     // title #1 first; #2/#3 deduped
    }

    @Test("discover query: clean catalog-wide browse (vote floor + non-fiction exclusion), nil for non-pure")
    func test_discoverQuery() {
        let q = FacetQuery.parse("spanish series").discoverQuery()
        #expect(q?.mediaType == .tv && q?.originCountry == ["ES"])
        #expect(q?.voteCountGte == FacetQuery.defaultMinVotes)
        #expect(q?.withoutGenres.contains(FacetQuery.TVGenre.reality) == true)   // News/Talk/Reality dropped
        // A movie facet drops the TV-only noise exclusions.
        #expect(FacetQuery.parse("spanish movies").discoverQuery()?.withoutGenres.isEmpty == true)
        // The current scope supplies the type when the query didn't name one.
        #expect(FacetQuery.parse("80s korean").discoverQuery(defaultMediaType: .tv)?.mediaType == .tv)
        // Themed or non-facet ⇒ nil (those don't browse).
        #expect(FacetQuery.parse("spanish series about a heist").discoverQuery() == nil)
        #expect(FacetQuery.parse("batman").discoverQuery() == nil)
    }
}
