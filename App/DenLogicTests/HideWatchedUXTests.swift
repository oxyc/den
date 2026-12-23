import DenKit
import Testing
@testable import Den

/// AUD-06 — Hide-Watched empties-state reason + discoverability.
@MainActor
@Suite("Hide watched UX")
struct HideWatchedUXTests {
    @Test("filter-empty is distinguished from genuinely-no-content (AC1)")
    func test_hideWatched_filterEmptyState() {
        let item = MediaItem(identifier: MediaIdentifier(1, .movie), title: "M", overview: "",
                             posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
        let raw = [MediaRow(id: "t", title: "T", items: [item])]
        #expect(HomeModel.isFilteredToEmpty(rawRows: raw, visible: [], hideWatched: true))     // hid it all
        #expect(!HomeModel.isFilteredToEmpty(rawRows: raw, visible: [], hideWatched: false))   // filter off
        #expect(!HomeModel.isFilteredToEmpty(rawRows: [], visible: [], hideWatched: true))     // no content at all
        #expect(!HomeModel.isFilteredToEmpty(rawRows: raw, visible: raw, hideWatched: true))   // still has rows
    }
}
