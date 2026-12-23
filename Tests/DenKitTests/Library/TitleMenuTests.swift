import Testing
@testable import DenKit

@Suite("A title card's menu offers the web poster menu's actions")
struct TitleMenuTests {
    @Test("a film offers Play, one Play on per TV, then the library writes and Share, in the web's order")
    func test_filmOffersTheWebOrder() {
        var menu = TitleMenu(type: .movie)
        menu.playTargets = ["tv-1", "tv-2"]
        menu.listed = true
        menu.reaction = .like
        #expect(menu.actions == [
            .play(resume: nil), .playOn(device: "tv-1"), .playOn(device: "tv-2"),
            .watchlist(listed: true), .seen(false),
            .reaction(.dislike, selected: false), .reaction(.like, selected: true),
            .reaction(.love, selected: false),
            .share,
        ])
    }

    @Test("a series in Continue Watching resumes its episode and can be removed from the row")
    func test_continuingSeriesResumesAndDismisses() {
        let at = EpisodeCoord(season: 2, episode: 3)
        var menu = TitleMenu(type: .tv)
        menu.resume = at
        menu.playTargets = ["tv-1"]
        menu.continueWatching = true
        #expect(menu.actions.prefix(2) == [.play(resume: at), .playOn(device: "tv-1")])
        #expect(menu.actions.contains(.removeFromContinueWatching))
        #expect(menu.actions.last == .share)
    }

    @Test("a series with no episode to resume offers no Play anywhere, but every library write")
    func test_seriesWithoutEpisodeHasNoPlay() {
        var menu = TitleMenu(type: .tv)
        menu.playTargets = ["tv-1"]
        menu.seen = true
        let actions = menu.actions
        #expect(!actions.contains { if case .play = $0 { true } else if case .playOn = $0 { true } else { false } })
        #expect(actions.first == .watchlist(listed: false))
        #expect(actions.contains(.seen(true)))
    }

    @Test("Remove from Continue Watching appears only on that row, for a film as for a series")
    func test_dismissOnlyOnTheRow() {
        var film = TitleMenu(type: .movie)
        film.continueWatching = true
        var elsewhere = TitleMenu(type: .tv)
        elsewhere.resume = EpisodeCoord(season: 1, episode: 1)
        var elsewhereFilm = TitleMenu(type: .movie)
        #expect(film.actions.contains(.removeFromContinueWatching))
        #expect(!elsewhere.actions.contains(.removeFromContinueWatching))
        #expect(!elsewhereFilm.actions.contains(.removeFromContinueWatching))
        elsewhereFilm.continueWatching = true
        #expect(elsewhereFilm.actions.last == .share)
    }

    @Test("Remove from Coming up appears only on that row, and only for a series")
    func test_removeFromComingUp() {
        var series = TitleMenu(type: .tv)
        series.comingUp = true
        #expect(series.actions.contains(.removeFromComingUp))
        #expect(!series.actions.contains(.removeFromContinueWatching), "its own label, the same dismissal")
        var film = TitleMenu(type: .movie)
        film.comingUp = true
        #expect(!film.actions.contains(.removeFromComingUp))
        #expect(!TitleMenu(type: .tv).actions.contains(.removeFromComingUp))
    }

    @Test("without the season layout a series can still be un-marked, but not marked Seen")
    func test_seriesSeenNeedsItsLayout() {
        var unseen = TitleMenu(type: .tv)
        unseen.canMarkSeriesSeen = false
        var seen = unseen
        seen.seen = true
        var film = TitleMenu(type: .movie)
        film.canMarkSeriesSeen = false
        #expect(!unseen.actions.contains(.seen(false)))
        #expect(seen.actions.contains(.seen(true)))
        #expect(film.actions.contains(.seen(false)))
    }
}
