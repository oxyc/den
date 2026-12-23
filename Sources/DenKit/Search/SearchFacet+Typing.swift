import Foundation

/// What picked facets do while a query is typed, as Den Web's Search does it. Picks are kept, never cleared by
/// typing. The genres among them narrow the typed results; the other picks can't be combined with a query (atlas
/// ranks a mood's row, and TMDB's search takes no genre or country), so they wait, unapplied, until the query is
/// cleared and the picks browse again.
extension SearchFacet {
    /// A query is being typed once it has two characters: from then on text search runs and the picks wait.
    public static func isTyping(_ query: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
    }

    /// The genre ids of the picks that narrow typed results.
    public static func narrowingGenres(_ facets: [SearchFacet]) -> [Int] {
        facets.filter { $0.group == .genre }.compactMap { Int($0.id.replacingOccurrences(of: "genre-", with: "")) }
    }

    /// Typed results narrowed by the picked genres: a title must carry every one, read in its own type through the
    /// closest counterpart (`GenreCatalog.equivalent`) when the genre was picked for the other type. People drop
    /// out while a genre narrows. `space` is the type the genres were picked under; All picks films' genres.
    /// Untouched when no query is typed or no genre is picked.
    public static func narrowingTyped(_ items: [SearchItem], query: String, facets: [SearchFacet],
                                      space: MediaType?) -> [SearchItem] {
        let genres = narrowingGenres(facets)
        guard isTyping(query), !genres.isEmpty else { return items }
        let from: MediaType = space == .tv ? .tv : .movie
        return items.filter { item in
            guard case .media(let media) = item else { return false }
            return genres.allSatisfy { genre in
                media.genreIDs.contains(GenreCatalog.equivalent(genre, from: from, to: media.mediaType) ?? genre)
            }
        }
    }
}
