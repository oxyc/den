import DenKit
import Foundation
import Testing
@testable import Den

/// V2-35 — hide-watched filter on the discovery grids (default off).
@MainActor
@Suite("Hide watched")
struct HideWatchedTests {
    private func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "M\(id)", overview: "",
                  posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    @Test("hideWatched on drops watched titles; off keeps them (default off)")
    func test_hideWatched() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let watched = item(1), unseen = item(2)
        await library.toggleWatched(watched)

        // AC2 — default off → nothing hidden.
        #expect(library.hidingWatched([watched, unseen], when: false).count == 2)
        // AC1 — on → the watched title is filtered out.
        let shown = library.hidingWatched([watched, unseen], when: true)
        #expect(shown.map(\.identifier) == [unseen.identifier])
    }

    @Test("hideWatched preference defaults to off and persists")
    func test_hideWatched_pref() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let prefs = UserPreferences(defaults: defaults)
        #expect(prefs.hideWatched == false)
        prefs.setHideWatched(true)
        #expect(UserPreferences(defaults: defaults).hideWatched == true)
    }
}
