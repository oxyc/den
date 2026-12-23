import Foundation
import Testing
@testable import DenKit

/// Picks kept while typing, as Den Web does it: genres narrow the typed results, everything else waits.
@Suite("Search facets while typing")
struct SearchFacetTypingTests {
    private func genre(_ id: Int) -> SearchFacet {
        SearchFacet(id: "genre-\(id)", label: "G\(id)", group: .genre, searchTerm: "g\(id)")
    }

    private let mood = SearchFacet(id: "mood-cosy", label: "Cosy", group: .mood, searchTerm: "cosy")

    private func media(_ id: Int, _ type: MediaType, genres: [Int]) -> SearchItem {
        .media(MediaItem(identifier: MediaIdentifier(id, type), title: "T\(id)", overview: "", posterPath: nil,
                         backdropPath: nil, voteAverage: 0, releaseDate: nil, genreIDs: genres))
    }

    @Test("typing starts at two characters")
    func typingThreshold() {
        #expect(!SearchFacet.isTyping(" a "))
        #expect(SearchFacet.isTyping("ab"))
    }

    @Test("every picked genre must match; people drop out; other picks don't narrow")
    func genresNarrowTogether() {
        let items = [media(1, .movie, genres: [18, 35]), media(2, .movie, genres: [18]),
                     .person(Person(id: TMDBID(9), name: "P", biography: "", profilePath: nil,
                                    knownForDepartment: nil, birthday: nil, placeOfBirth: nil))]
        let narrowed = SearchFacet.narrowingTyped(items, query: "heist", facets: [genre(18), genre(35), mood],
                                                  space: .movie)
        #expect(narrowed.map(\.id) == [items[0].id])
        #expect(SearchFacet.narrowingTyped(items, query: "heist", facets: [mood], space: .movie) == items,
                "a mood waits while typing; it does not narrow")
    }

    @Test("a genre picked for films reads through its series counterpart")
    func counterpartGenre() {
        // Science Fiction (878) on a series is Sci-Fi & Fantasy (10765).
        let series = media(3, .tv, genres: [10765])
        #expect(SearchFacet.narrowingTyped([series], query: "space", facets: [genre(878)], space: nil) == [series])
    }

    @Test("nothing narrows before a query is typed")
    func notTyping() {
        let items = [media(2, .movie, genres: [18])]
        #expect(SearchFacet.narrowingTyped(items, query: "a", facets: [genre(35)], space: .movie) == items)
    }
}
