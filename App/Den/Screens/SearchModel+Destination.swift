import DenKit
import Foundation

extension SearchModel {
    enum Destination: String, CaseIterable, Identifiable {
        case titles, people
        var id: String { rawValue }
        var title: String { rawValue == "titles" ? "Titles" : "People" }
    }

    var peopleUnavailable: Bool { destination == .people && discovery.restrictsToEligible }

    var isBrowsing: Bool {
        destination == .titles
            && (activeGenre != nil || activeRecipe != nil || activeSuggestions
                || activeFacetQuery != nil || picksApply)
    }

    /// Menu steps back to the default feed from a category, recipe, facet query or picked filters. On the default
    /// feed itself (Your Suggestions, nothing picked) there is nothing to step back to, so Menu must fall through to
    /// the shell's back: handling it there only reloaded Suggestions, and Menu could never leave Search.
    var exitReturnsToSuggestions: Bool {
        isBrowsing && !(activeSuggestions && !picksApply)
    }

    func cancel() {
        generation += 1
        browseID += 1
        searchTask?.cancel()
        focusTask?.cancel()
        approvalRefreshTask?.cancel()
    }

    func setDestination(_ newDestination: Destination) {
        guard destination != newDestination else { return }
        searchTask?.cancel()
        focusTask?.cancel()
        approvalRefreshTask?.cancel()
        generation += 1
        browseID += 1
        destination = newDestination
        activeGenre = nil
        activeRecipe = nil
        activeSuggestions = false
        activeFacetQuery = nil
        selectedFacets = []
        pageFailure = nil
        resultsGeneration &+= 1
        state = .empty
        if query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 {
            searchTask = Task { [weak self] in await self?.timedRun() }
        } else if newDestination == .titles {
            Task { await exploreSuggestions() }
        }
    }

    /// Keep titles and people in separate uniform grids. A progressive title without enough metadata to enforce
    /// content preferences waits for its settled snapshot rather than flashing briefly and then disappearing.
    func filter(_ items: [SearchItem], settled: Bool) -> [SearchItem] {
        items.filter { item in
            switch item {
            case .media(let media):
                guard destination == .titles else { return false }
                if let type = scope.mediaType, media.mediaType != type { return false }
                if !settled, media.posterPath == nil, media.genreIDs.isEmpty, preferences.filtersByContent {
                    return false
                }
                return !preferences.isHidden(media, ignoringYearFloor: true, ignoringMissingPoster: !settled)
            case .person:
                return destination == .people
            }
        }
    }
}
