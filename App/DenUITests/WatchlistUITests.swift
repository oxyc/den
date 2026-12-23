import XCTest

@MainActor
extension ScreenUITests {
    func test_watchlist_savedMovieCanMarkWatchedAndRestoresFocus() {
        let app = launch(deeplink: "den://tab/watchlist", extraArgs: ["--watchlist-layout"])
        XCTAssertTrue(app.staticTexts["Watchlist · Movies"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) { app.focusedIdentifier == "poster_movie_1" })

        XCUIRemote.shared.press(.select, forDuration: 1.2)
        let markWatched = menuAction("Mark Watched", in: app)
        XCTAssertTrue(markWatched.waitForExistence(timeout: 3))
        XCTAssertTrue(menuAction("Remove from Watchlist", in: app).exists)
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedIdentifier == "poster_movie_3" },
                      "focus moves to the surviving saved movie")
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier == "poster_movie_1" },
                      "the mutation moves the movie into Watched")
        XCUIRemote.shared.press(.select, forDuration: 1.2)
        XCTAssertTrue(menuAction("Mark Unwatched", in: app).waitForExistence(timeout: 3),
                      "the watched grid resolves the mutated record")
    }

    func test_watchlist_savedSeriesCanRemoveAndRestoresFocus() {
        let app = launch(deeplink: "den://tab/watchlist", extraArgs: ["--watchlist-layout"])
        XCTAssertTrue(app.staticTexts["Watchlist · Series"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) { app.focusedIdentifier == "poster_tv_102" })

        XCUIRemote.shared.press(.select, forDuration: 1.2)
        XCTAssertTrue(menuAction("Mark Watched", in: app).waitForExistence(timeout: 3))
        let remove = menuAction("Remove from Watchlist", in: app)
        XCTAssertTrue(remove.exists)
        XCUIRemote.shared.press(.down)
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedIdentifier == "poster_tv_103" },
                      "focus moves to the surviving saved series")
        XCTAssertTrue(app.descendants(matching: .any)["poster_tv_102"].waitForNonExistence(timeout: 5),
                      "Remove commits against the actual saved library record")
    }

    func test_watchlist_rowsThenWatchedGridNavigate() {
        let app = launch(deeplink: "den://tab/watchlist", extraArgs: ["--watchlist-layout"])

        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Watchlist · Movies"].exists, "saved movies are their own row")
        XCTAssertTrue(app.staticTexts["Watchlist · Series"].exists, "saved series are their own row")
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["poster_tv_102"].exists)

        let watchedFilter = app.descendants(matching: .any)["watchlist_type_filter"]
        XCTAssertTrue(watchedFilter.waitForExistence(timeout: 5),
                      "a mixed Watched collection exposes All / Movies / Series above its grid")

        let watchedPosterIDs = ["poster_movie_2", "poster_tv_202"]
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) {
            watchedPosterIDs.contains(app.focusedIdentifier)
        }, "the rows and the filter lead down into the Watched grid")

        XCTAssertTrue(Remote.press(.up, in: app, max: 3) { ["All", "Movies", "Series"].contains(app.focusedLabel) },
                      "Up from the grid reaches the media-type filter")
        XCTAssertTrue(Remote.press(.down, in: app, max: 3) {
            watchedPosterIDs.contains(app.focusedIdentifier)
        })

        XCUIRemote.shared.press(.select, forDuration: 1.2)
        let markUnwatched = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Mark Unwatched")).firstMatch
        XCTAssertTrue(markUnwatched.waitForExistence(timeout: 3),
                      "long-press keeps the library actions on grid cells")
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(Remote.waitFocus(in: app) { watchedPosterIDs.contains(app.focusedIdentifier) })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10),
                      "Select on a grid poster still opens its detail screen")
    }

    /// Mock Oldboy is the only title watched in October 2023. Unmarking it removes that month's whole grid,
    /// and focus has to land on a card still in Watched rather than falling through to the tab bar.
    func test_watchlist_unmarkingOnlyTitleInMonthKeepsFocus() {
        let app = launch(deeplink: "den://tab/watchlist", extraArgs: ["--watchlist-layout"])
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier == "poster_movie_203" },
                      "the lone October title is reachable")
        XCTAssertTrue(app.staticTexts["October 2023"].exists)

        XCUIRemote.shared.press(.select, forDuration: 1.2)
        let markUnwatched = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Mark Unwatched")).firstMatch
        XCTAssertTrue(markUnwatched.waitForExistence(timeout: 3))
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.staticTexts["October 2023"].waitForNonExistence(timeout: 5), "the month is gone")
        let neighbours = ["poster_movie_2", "poster_tv_202"]
        XCTAssertTrue(Remote.waitFocus(in: app) { neighbours.contains(app.focusedIdentifier) },
                      "focus moves to the neighbouring month's card; got \(app.focusedIdentifier)")
    }

    private func menuAction(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
    }
}
