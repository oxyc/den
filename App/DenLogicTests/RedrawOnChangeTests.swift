import DenKit
import Foundation
import Observation
import Testing
@testable import Den

/// A screen redraws for what changed, not for a value written again: every return to a tab re-filters and every
/// keystroke re-runs the search. The observation skips an equal write of an Equatable value by itself; these are the
/// states it cannot compare (`Loadable`).
@MainActor
@Suite("Redraw only on change")
struct RedrawOnChangeTests {
    /// Whether `body` wrote anything `read` observes.
    private func notifies(_ read: @escaping () -> Void, after body: () async -> Void) async -> Bool {
        let fired = Fired()
        withObservationTracking(read) { fired.value = true }
        await body()
        return fired.value
    }

    private final class Fired: @unchecked Sendable { var value = false }

    private func defaults() -> UserDefaults { UserDefaults(suiteName: "den.test.\(UUID().uuidString)")! }

    @Test("re-filtering Home with nothing changed writes nothing it draws")
    func test_homeRefilterWritesNothing() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.toggleWatchlist(MediaItem(identifier: MediaIdentifier(1, .movie), title: "Saved", overview: "",
                                                posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7,
                                                releaseDate: nil))
        let model = HomeModel(discovery: MockDiscovery(), preferences: UserPreferences(), library: library,
                              episodeProgress: EpisodeProgressStore(defaults: defaults()))
        await model.load()
        await model.continueTask?.value
        let redrew = await notifies({
            _ = model.state; _ = model.watchlistItems; _ = model.filteredToEmpty; _ = model.continueItems
        }, after: {
            model.refilter()
            await model.continueTask?.value
        })
        #expect(!redrew, "the same rows, watchlist and empty state are not written again")
    }

    @Test("a search that answers what is already shown writes nothing the page draws")
    func test_searchSameAnswerWritesNothing() async {
        let model = SearchModel(discovery: MockDiscovery(), preferences: UserPreferences(),
                                library: LibraryModel(store: InMemoryLibraryStore()))
        model.query = "mock"
        await model.searchTask?.value
        guard case .loaded = model.state else { Issue.record("no results"); return }
        let redrew = await notifies({
            _ = model.state; _ = model.activeGenre; _ = model.activeSuggestions; _ = model.needsKey
        }, after: {
            await model.run()
        })
        #expect(!redrew, "the same results and filters are not written again")
    }
}
