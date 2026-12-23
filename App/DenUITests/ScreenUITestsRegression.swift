import XCTest

/// Regression net for the UI we've been iterating on (season tabs, search genre browse, reactions,
/// settings, unreleased episodes, continue-watching). Behavioral — asserts the rendered data + focus
/// + navigation under `--uitesting` (MockDiscovery), not pixels.
extension ScreenUITests {

    func test_reg_watchlistMutationDoesNotTrapActionRowFocus() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail")
        XCTAssertTrue(Remote.press(.down, in: app, max: 5) {
            app.focusedIdentifier.hasSuffix("_button")
        }, "reach actions")
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) {
            app.focusedIdentifier == "watchlist_button"
        } || Remote.press(.left, in: app, max: 8) {
            app.focusedIdentifier == "watchlist_button"
        }, "focus Watchlist")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.buttons["watchlist_button"].waitForExistence(timeout: 5),
                      "Watchlist mutation keeps its control alive")
        XCTAssertTrue(Remote.press(.down, in: app, max: 4) {
            app.focusedIdentifier.hasPrefix("reaction_")
        }, "Down leaves the rebuilt action row")
    }

    func test_explore_showsGenreChips() {
        let app = launch(deeplink: "den://tab/search")
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].waitForExistence(timeout: 10),
                      "Explore shows the category filter rail")
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1"].waitForExistence(timeout: 10),
                      "and recommendations across all by default (no category needed)")
    }

    // MARK: - Season tabs (scrolling strip, not a truncated segmented control)

    func test_reg_seasonTabsRenderAllSeasons() {
        let app = launch(deeplink: "den://media/tv/101")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "series detail")
        XCTAssertTrue(app.descendants(matching: .any)["season_tabs"].waitForExistence(timeout: 5), "season tabs render")
        // The segmented Picker exposes every season segment (first + last present).
        XCTAssertTrue(app.descendants(matching: .any)["Season 1"].exists, "first season")
        XCTAssertTrue(app.descendants(matching: .any)["Season 8"].exists, "last season")
    }

    // MARK: - Search: genre browse layout (unified .searchable, no Back button)

    private func openGenre(_ app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].waitForExistence(timeout: 10), "genre bar")
        XCTAssertTrue(app.focusFirstCategory(), "focus a category in the rail")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1020"].waitForExistence(timeout: 10), "genre page 1")
    }

    func test_reg_genreKeepsScopeTabs() {
        let app = launch(deeplink: "den://tab/search")
        openGenre(app)
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_movies"].exists,
                      "the scope filters stay available in the rail")
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].exists,
                      "the category rail stays visible so you can switch genres")
    }

    func test_reg_genreHasNoBackButton() {
        let app = launch(deeplink: "den://tab/search")
        openGenre(app)
        XCTAssertFalse(app.descendants(matching: .any)["clear_explore"].exists,
                       "no Back button — the category rail is always there")
    }

    func test_reg_genrePageFailureRetainsCardsAndRetriesExactPage() {
        let app = launch(
            deeplink: "den://tab/search", mock: "paging-error",
            extraArgs: ["--focus-settle-ms", "3600000"]
        )
        openGenre(app)
        let firstPageCard = app.descendants(matching: .any)["poster_movie_1020"]
        XCTAssertTrue(firstPageCard.exists, "page one is visible before the continuation fails")
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) {
            app.focusedIdentifier.hasPrefix("poster_")
        }, "enter the loaded grid")

        // SwiftUI exposes a Button with a combined accessibility element as an `Other` on tvOS;
        // query by the stable identifier across element types, as the user-facing focus target does.
        let retry = app.descendants(matching: .any)["search_page_retry"]
        _ = Remote.press(.down, in: app, max: 12) { retry.exists }
        XCTAssertTrue(retry.waitForExistence(timeout: 5), "page-two failure is visible at the retained tail")
        XCTAssertTrue(firstPageCard.exists, "the failed continuation does not replace page one")
        XCTAssertEqual(retry.label,
                       "Couldn’t load more. Couldn’t reach TMDB. Check your connection. Retry.")
        XCTAssertTrue(Remote.press(.down, in: app, max: 8) { retry.hasFocus },
                      "the continuation Retry is reachable after the retained cards")
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1040"].waitForExistence(timeout: 10),
                      "Retry asks for page two again and appends it")
        XCTAssertFalse(retry.exists, "successful durable page recovery clears the notice")
        XCTAssertTrue(firstPageCard.exists, "recovery keeps the earlier page in place")
    }

    func test_reg_relatedRowPageFailureRetainsCardsAndRetriesExactPage() {
        let app = launch(deeplink: "den://media/movie/1", mock: "paging-error")
        // The deterministic detail has many cast-filmography rows before recommendations. Scope the card
        // assertion to the actual More Like This row so an identical fixture card in an earlier row cannot
        // satisfy the test while focus is still several shelves away.
        let relatedRow = app.otherElements["row_More Like This"]
        XCTAssertTrue(Remote.press(.down, in: app, max: 80) { relatedRow.exists },
                      "realize the production More Like This shelf")
        let firstPageCard = relatedRow.descendants(matching: .any)["poster_movie_2"]
        XCTAssertTrue(Remote.press(.down, in: app, max: 80) { firstPageCard.hasFocus },
                      "focus the production More Like This shelf")
        XCTAssertTrue(firstPageCard.exists, "More Like This retains its first page")

        let retry = app.descendants(matching: .any)["row_More Like This_page_retry"]
        _ = Remote.press(.down, in: app, max: 20) { retry.exists }
        XCTAssertTrue(retry.waitForExistence(timeout: 5), "the shelf exposes its page-two failure")
        XCTAssertTrue(firstPageCard.exists, "the failed continuation leaves earlier cards visible")
        XCTAssertEqual(retry.label,
                       "More Like This. Couldn’t load. Couldn’t reach TMDB. Check your connection. Retry.")
        XCTAssertTrue(Remote.press(.down, in: app, max: 10) { retry.hasFocus },
                      "the named shelf Retry is focusable after its retained cards")
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_5040"].waitForExistence(timeout: 10),
                      "Retry appends the same second recommendations page")
        XCTAssertFalse(retry.exists, "successful recovery clears the shelf notice")
        XCTAssertTrue(firstPageCard.exists, "recovery keeps page one in place")
    }

    func test_reg_genreScopeSwitchToSeries() {
        // Your Suggestions sits between the first category and the Series filter, and the rail opens what
        // focus rests on. Any finite settle races the test's own focus queries, which took 1.6 s between two
        // presses on a loaded machine and opened Suggestions. This test opens and re-scopes with Select, so it
        // turns rest-to-open off with an hour's settle: passing over Suggestions can then never open it.
        let app = launch(deeplink: "den://tab/search", extraArgs: ["--focus-settle-ms", "3600000"])
        openGenre(app)   // movie posters (1020+) under the default All scope; focus stays on the chip
        XCTAssertTrue(Remote.press(.up, in: app, max: 6) { app.focusedLabel == "Series" },
                      "focus the Series filter; focused=\(app.focusedLabel)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["poster_tv_2020"].waitForExistence(timeout: 10),
                      "switching scope to Series reloads the genre as series")
    }

    func test_reg_genreMenuDeselects() {
        let app = launch(deeplink: "den://tab/search")
        openGenre(app)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1"].waitForExistence(timeout: 5),
                      "Menu deselects the category and returns recommendations, still on Search")
    }

    // MARK: - ReactionControl (focus-only labels + exclusive active state)

    private func focusReactions(_ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail")
        XCTAssertTrue(Remote.press(.down, in: app, max: 10) { app.focusedIdentifier.hasPrefix("reaction_") }, "reach reactions")
    }

    func test_reg_reactionLabelsHiddenUntilFocus() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail")
        XCTAssertFalse(app.staticTexts["Love"].exists, "labels hidden until a reaction is focused")
    }

    func test_reg_reactionTogglesActive() {
        let app = launch(deeplink: "den://media/movie/1")
        focusReactions(app)
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedIdentifier == "reaction_love" }, "focus Love")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["reaction_love"].isSelected, "Love becomes active")
        XCUIRemote.shared.press(.select)
        XCTAssertFalse(app.descendants(matching: .any)["reaction_love"].isSelected, "selecting again clears it")
    }

    func test_reg_reactionExclusive() {
        let app = launch(deeplink: "den://media/movie/1")
        focusReactions(app)
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedIdentifier == "reaction_love" }, "focus Love")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(Remote.press(.left, in: app, max: 4) { app.focusedIdentifier == "reaction_like" }, "focus Like")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["reaction_like"].isSelected, "Like is now active")
        XCTAssertFalse(app.descendants(matching: .any)["reaction_love"].isSelected, "Love deactivated (exclusive)")
    }

    // MARK: - Settings (one TMDB key row)

    func test_reg_settingsSingleTMDBRow() {
        let app = launch(deeplink: "den://settings")
        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 10), "settings")
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_status"].waitForExistence(timeout: 5), "the one TMDB status")
        XCTAssertFalse(app.staticTexts["TMDB API key"].exists, "the duplicate 'TMDB API key' row is gone")
    }

    func test_reg_settingsTMDBKeyOpensEntry() {
        let app = launch(deeplink: "den://settings")
        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 10), "settings")
        XCTAssertTrue(Remote.press(.down, in: app, max: 10) { app.focusedLabel.contains("TMDB") }, "focus the TMDB key row")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_key_screen"].waitForExistence(timeout: 5),
                      "the TMDB key row opens the key-entry screen")
    }

    // MARK: - Episodes (air dates / not-yet-aired)

    func test_reg_airedEpisodeHasNoAirDate() {
        let app = launch(deeplink: "den://season/tv/101/1")
        XCTAssertTrue(app.descendants(matching: .any)["episode_1"].waitForExistence(timeout: 10), "episode 1")
        XCTAssertFalse(app.descendants(matching: .any)["episode_airdate_1"].exists,
                       "an already-aired episode shows no air-date label")
    }

    // MARK: - Continue Watching (seeded started series)

    func test_reg_detailContinueHeroForStartedSeries() {
        let app = launch(deeplink: "den://media/tv/101")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "series detail")
        XCTAssertTrue(app.descendants(matching: .any)["continue_hero"].waitForExistence(timeout: 5),
                      "a started series shows the Continue hero")
        let progress = app.descendants(matching: .any)["continue_progress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 2), "the resumed episode shows progress")
        XCTAssertEqual(progress.value as? String, "45 percent",
                       "detail Continue uses the same episode fraction as the episode list and Home card")
    }

    func test_reg_homeContinueWatchingRow() {
        let app = launch(deeplink: "den://tab/home")
        XCTAssertTrue(app.descendants(matching: .any)["continue_watching_row"].waitForExistence(timeout: 10),
                      "Home shows a Continue Watching row")
        XCTAssertTrue(app.descendants(matching: .any)["cw_tv_101"].exists, "the started series is in it")
    }

    // MARK: - Detail watch state (Mark Seen asks which season, then rolls the series up to All watched)

    /// Seen on a series opens the season picker rather than marking immediately. The two season buttons used
    /// to sit beside the season tabs, where selection follows focus — so reaching either one re-opened a
    /// different season on the way and it acted on that one. "Whole series" is the first row, which is what
    /// this button did before, so the roll-up it used to perform is one press further in.
    func test_reg_seenButtonMarksAllWatched() {
        let app = launch(deeplink: "den://media/tv/101")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "series detail")
        XCTAssertTrue(Remote.press(.down, in: app, max: 8) { app.focusedIdentifier.hasSuffix("_button") }, "reach the actions")
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedIdentifier == "seen_button" }, "focus Mark Seen")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["season_action_view"].waitForExistence(timeout: 5),
                      "Mark Seen opens the season picker")
        XCTAssertTrue(app.descendants(matching: .any)["season_action_all"].waitForExistence(timeout: 5),
                      "and offers the whole series")
        // `defaultFocus` should have landed there already; steer only if it hasn't, so the test proves the
        // action rather than the focus engine.
        if app.focusedIdentifier != "season_action_all" {
            XCTAssertTrue(Remote.press(.up, in: app, max: 8) { app.focusedIdentifier == "season_action_all" },
                          "reach the whole-series row")
        }
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["All watched"].waitForExistence(timeout: 5),
                      "picking Whole series rolls the show up to 'All watched'")
    }
}
