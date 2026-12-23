import DenKit
import Foundation
import Testing
@testable import DenLibraryClient

/// V2-39 — the Watched list reflects watched titles and un-marking removes them.
@MainActor
@Suite("Watched section")
struct WatchedSectionTests {
    @Test("a watched title lists in .watched; un-marking removes it")
    func test_watchedSection() async {
        let model = LibraryModel(store: InMemoryLibraryStore())
        let m = MediaItem(identifier: MediaIdentifier(1, .movie), title: "M1", overview: "",
                          posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
        await model.toggleWatched(m)
        await model.refresh()
        #expect(model.watched.map(\.id) == [m.identifier])   // AC1

        await model.toggleWatched(m)   // un-mark
        await model.refresh()
        #expect(model.watched.isEmpty)                        // AC2
    }
}
