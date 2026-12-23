import DenKit
import Foundation

extension SearchModel {
    /// The canonical query for the active explicit facets, parsed text facet, recipe or genre.
    var activeQuery: DiscoverQuery? {
        if picksApply { return facetDiscoverQuery }
        if let activeFacetQuery { return activeFacetQuery }
        if let activeRecipe {
            let target = scope.mediaType ?? activeRecipe.query.mediaType
            return activeRecipe.query.retargeted(to: target) ?? activeRecipe.query
        }
        if let activeGenre {
            return DiscoverQuery(mediaType: scope.mediaType ?? .movie, genres: [activeGenre.id],
                                 primaryGenre: activeGenre.id)
        }
        return nil
    }

    /// The picked facets browse only while no query is typed; typing keeps them, waiting (`SearchFacet.isTyping`).
    var picksApply: Bool { !selectedFacets.isEmpty && !SearchFacet.isTyping(query) }

    /// The query was cleared below two characters. Picked facets stayed while it was typed (genres narrowed the
    /// results, the rest waited); they browse again now. True while picks are held, so the caller leaves the
    /// suggestions feed alone.
    func resumePicks(clearedFrom old: String) -> Bool {
        guard !selectedFacets.isEmpty else { return false }
        if SearchFacet.isTyping(old) { Task { await applyFacets() } }
        return true
    }

    /// Typed results narrowed by the picked genres, as Den Web and the iPhone narrow them.
    func narrowedByPicks(_ items: [SearchItem]) -> [SearchItem] {
        SearchFacet.narrowingTyped(items, query: query, facets: selectedFacets, space: scope.mediaType)
    }

    var facetDiscoverQuery: DiscoverQuery {
        SearchFacet.discoverQuery(selectedFacets, mediaType: scope.mediaType ?? .movie)
    }

    var facetCatalog: [SearchFacet] {
        SearchFacet.catalog(mediaType: scope.mediaType, hiddenGenres: preferences.excludedGenreIDs)
    }

    func toggle(_ facet: SearchFacet) async {
        selectedFacets = SearchFacet.toggled(facet, in: selectedFacets)
        await picksChanged()
    }

    func clearFacets() async {
        selectedFacets = []
        await picksChanged()
    }

    /// While a query is typed the picks only narrow its results, so the search runs again; otherwise they browse.
    private func picksChanged() async {
        if SearchFacet.isTyping(query) {
            if isSearchingText {
                await run()
            } else {
                await startFacetBrowse(FacetQuery.parse(query.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        } else if selectedFacets.isEmpty {
            await exploreSuggestions()
        } else {
            await applyFacets()
        }
    }

    func applyFacets() async {
        guard destination == .titles else { return }
        focusTask?.cancel()
        activeGenre = nil
        activeRecipe = nil
        activeSuggestions = false
        activeFacetQuery = nil
        guard !selectedFacets.isEmpty else {
            await exploreSuggestions()
            return
        }
        resetBrowse()
        await loadMoreGenre(initial: true)
    }
}
