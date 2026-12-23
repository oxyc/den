@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

@Suite("Mobile discovery visibility")
@MainActor
struct MobileDiscoveryVisibilityTests {
    @Test("Home rows drop adult and no-poster titles, with or without loaded preferences")
    func homeRowsApplySharedVisibilityRules() {
        let shelf = DiscoveryShelf(id: "popular", title: "Popular", items: [
            Self.title(1), Self.title(2, adult: true), Self.title(3, poster: nil),
        ])
        for preferences in [nil, PairedPlaybackPreferences()] {
            let rows = MobileHomeModel.visible([shelf], preferences: preferences, library: nil)
            #expect(rows.flatMap(\.items).map(\.identifier) == [MediaIdentifier(1, .movie)])
        }
        let hidden = DiscoveryShelf(id: "adult", title: "Adult", items: [Self.title(4, adult: true)])
        #expect(MobileHomeModel.visible([hidden], preferences: nil, library: nil).isEmpty)
    }

    private static func title(_ id: Int, adult: Bool = false, poster: String? = "/p.jpg") -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "", posterPath: poster,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil, adult: adult)
    }
}
