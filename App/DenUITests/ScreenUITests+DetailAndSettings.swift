import XCTest

@MainActor
extension ScreenUITests {
    func test_watchlist_showsSections() {
        let app = launch(deeplink: "den://tab/watchlist")
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Watchlist"].waitForExistence(timeout: 5))
    }

    func test_trailer_playsInline() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10))
        _ = Remote.press(.down, in: app) { app.focusedIdentifier.hasSuffix("_button") }
        let reached = Remote.press(.right, in: app) { app.focusedIdentifier == "trailer_button" }
            || Remote.press(.left, in: app) { app.focusedIdentifier == "trailer_button" }
        XCTAssertTrue(reached, "reach Trailer; focused=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)
        let trailer = app.descendants(matching: .any)["trailer_player"]
        XCTAssertTrue(trailer.waitForExistence(timeout: 12), "inline trailer opens its player")
    }

    func test_trailer_hiddenWhenNoTrailer() {
        let app = launch(deeplink: "den://media/movie/404")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10))
        _ = Remote.press(.down, in: app) { app.focusedIdentifier.hasSuffix("_button") }
        XCTAssertTrue(app.buttons["watchlist_button"].exists || app.buttons["play_button"].exists)
        XCTAssertFalse(app.buttons["trailer_button"].exists)
    }

    func test_detail_reactionControl() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10))
        let reaction = app.descendants(matching: .any).matching(identifier: "reaction_love").firstMatch
        XCTAssertTrue(reaction.waitForExistence(timeout: 5))
    }

    func test_settings_rendersWithAttribution() {
        let app = launch(deeplink: "den://tab/settings")
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_attribution"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Advanced"].waitForExistence(timeout: 10))
    }

    func test_subtitleLanguageSettingsRender() {
        let app = launch(deeplink: "den://settings/subtitles")
        XCTAssertTrue(app.descendants(matching: .any)["subtitle_language_screen"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["sublang_es"].waitForExistence(timeout: 3))
    }

    func test_termsRenders() {
        let app = launch(deeplink: "den://settings/terms")
        XCTAssertTrue(app.descendants(matching: .any)["terms_screen"].waitForExistence(timeout: 10))
    }

    func test_licencesOpenABundledText() {
        let app = launch(deeplink: "den://settings/licences")
        XCTAssertTrue(app.descendants(matching: .any)["licences_screen"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 3) { app.focusedLabel.contains("FFmpeg") },
                      "focus reaches the first licence row (got: \(app.focusedLabel))")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["licence_text_screen"].waitForExistence(timeout: 10))
        let lgpl = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'GNU LESSER GENERAL PUBLIC LICENSE'"))
        XCTAssertTrue(lgpl.firstMatch.waitForExistence(timeout: 5), "the FFmpeg entry shows its bundled LGPL text")
    }

    func test_detail_seriesSeasonListsEpisodes() {
        let app = launch(deeplink: "den://season/tv/101/1")
        XCTAssertTrue(app.descendants(matching: .any)["season_episodes_screen"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["episode_1"].waitForExistence(timeout: 5))
    }

    func test_detail_seriesEpisodePlays() {
        let app = launch(deeplink: "den://season/tv/101/1")
        XCTAssertTrue(app.descendants(matching: .any)["episode_1"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier == "episode_1" })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["player_view"].waitForExistence(timeout: 10))
    }

    func test_home_youMightAlsoLikeRow() {
        let app = launch(deeplink: "den://tab/home")
        XCTAssertTrue(scrollToElement(app, "row_You Might Also Like", timeout: 12))
    }

    func test_detail_showsImdbRating() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10))
        let rating = app.descendants(matching: .any)["detail_rating"]
        XCTAssertTrue(rating.waitForExistence(timeout: 5))
        expectation(for: NSPredicate(format: "value CONTAINS 'IMDb' OR label CONTAINS 'IMDb'"), evaluatedWith: rating)
        waitForExpectations(timeout: 6)
    }

    func test_detail_castUpReachesReactions() {
        let app = launch(deeplink: "den://media/movie/550")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("person_") })
        XCUIRemote.shared.press(.right)
        XCUIRemote.shared.press(.up)
        XCTAssertTrue(app.focusedIdentifier.hasPrefix("reaction_") || app.focusedIdentifier.hasSuffix("_button"))
    }

    func test_person_rendersFilmography() {
        let app = launch(deeplink: "den://person/900")
        XCTAssertTrue(app.staticTexts["person_name"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["person_media_tabs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["All"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["Movies"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["Series"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["person_role_actor"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["person_role_director"].exists)
        XCTAssertTrue(firstPoster(app).waitForExistence(timeout: 5))
    }
}
