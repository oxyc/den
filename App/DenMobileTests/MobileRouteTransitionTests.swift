@testable import Den
import DenKit
import Foundation
import Testing

/// Regression guards for tap-to-first-content route transition signposts across tabs and pushed destinations.
@Suite("Mobile route transition signposts")
@MainActor
struct MobileRouteTransitionTests {
    @Test("tab changes, detail pushes, and person pushes begin transitions and complete on matching routes")
    func transitionsFollowRouterActions() {
        defer { ScreenMetrics.cancelTransition() }
        ScreenMetrics.cancelTransition()

        let router = MobileRouter()
        router.compactSelection = .movies
        #expect(ScreenMetrics.activeTransitionRoute == .movies)

        ScreenMetrics.completeTransition(for: .series, detail: "wrong route")
        #expect(ScreenMetrics.activeTransitionRoute == .movies, "a non-matching route must not close the transition")

        ScreenMetrics.completeTransition(for: .movies, detail: "cached")
        #expect(ScreenMetrics.activeTransitionRoute == nil)

        router.compactSelection = .settings
        #expect(ScreenMetrics.activeTransitionRoute == .settings)

        let item = MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Fight Club",
            overview: "", posterPath: nil, backdropPath: nil, voteAverage: 8.4, releaseDate: nil
        )
        router.showDetail(item)
        #expect(ScreenMetrics.activeTransitionRoute == .title,
                "pushing detail from Settings must keep .title even when compactSelection falls back to .home")
        ScreenMetrics.completeTransition(for: .title, detail: "primary content")
        #expect(ScreenMetrics.activeTransitionRoute == nil)

        router.showPerson(TMDBID(287))
        #expect(ScreenMetrics.activeTransitionRoute == .person)
        ScreenMetrics.completeTransition(for: .person, detail: "12 credit(s)")
        #expect(ScreenMetrics.activeTransitionRoute == nil)

        router.compactSelection = .watchlist
        #expect(ScreenMetrics.activeTransitionRoute == .watchlist)
        ScreenMetrics.cancelTransition()
        #expect(ScreenMetrics.activeTransitionRoute == nil)
    }
}
