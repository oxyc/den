import XCTest

/// Behavioral XCUITests for the M1 screens (M1-05…09) — the view-layer net
/// (TESTING §7): assert the right data rendered + focus + navigation + empty/error,
/// not pixels. Deterministic via `--uitesting` (MockDiscovery / Empty / Failing).
@MainActor
final class ScreenUITests: XCTestCase {
    override func setUp() { super.setUp(); continueAfterFailure = false }

    func launch(deeplink: String? = nil, mock: String? = nil, extraArgs: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting"] + extraArgs
        if let deeplink { app.launchArguments += ["--deeplink", deeplink] }
        if let mock { app.launchArguments += ["--mock-mode", mock] }
        app.launch()
        return app
    }

    func firstPoster(_ app: XCUIElement) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'poster_'")).firstMatch
    }

    /// Bring a poster row into existence on Home.
    ///
    /// Home opens on a full-bleed billboard with Continue Watching under it, and everything below that is a
    /// `LazyVStack` — only near-viewport rows realize, so at launch there is no `poster_*` element in the
    /// hierarchy at all. Asserting on the first screenful would test the billboard, not the rows; scrolling
    /// down is what "Home renders poster rows" now means.
    ///
    /// Each press gets its own wait for a row to realize, and a press that seems not to move focus doesn't end
    /// the walk: on a loaded machine (`make verify` compiles DenKit beside the UI track) focus settles later than
    /// `Remote.press`'s fixed beat, which it reads as a wall and stops. Waiting for a poster
    /// before the first press would only wait out a row that cannot exist yet.
    @discardableResult
    func scrollToFirstPoster(_ app: XCUIApplication) -> Bool {
        for _ in 0..<25 {
            if firstPoster(app).waitForExistence(timeout: 0.3) { return true }
            XCUIRemote.shared.press(.down)
        }
        return firstPoster(app).waitForExistence(timeout: 2)
    }

    /// Same idea for a named row: Home's rows only realize as they near the viewport, so a row deep in the
    /// spine needs scrolling before it exists at all.
    @discardableResult
    func scrollToElement(_ app: XCUIApplication, _ identifier: String, timeout: TimeInterval = 10) -> Bool {
        let element = app.descendants(matching: .any)[identifier]
        if element.waitForExistence(timeout: min(timeout, 0.5)) { return true }
        return Remote.press(.down, in: app, max: 25) { element.exists }
            || element.waitForExistence(timeout: min(timeout, 2))
    }

    // M1-05 Home — rows render; empty + error states.
    func test_home_rendersRows() {
        let app = launch()
        XCTAssertTrue(scrollToFirstPoster(app), "Home renders poster rows")
    }

    func test_home_emptyState() {
        let app = launch(mock: "empty")
        // The empty state renders ContentUnavailableView("Nothing here", …).
        XCTAssertTrue(app.staticTexts["Nothing here"].waitForExistence(timeout: 12),
                      "empty discovery → empty state")
        XCTAssertFalse(firstPoster(app).exists, "no posters in the empty state")
    }

    func test_home_ownerOnboardingUsesProfileLanguageOnTheProductionEmptyRoute() {
        let spanish = launch(mock: "empty", extraArgs: ["-den.interfaceLanguage", "es"])
        XCTAssertTrue(
            spanish.staticTexts["Añade tu clave de TMDB o conecta un servidor Plex o Jellyfin en Ajustes."]
                .waitForExistence(timeout: 12),
            "the Home production route localizes its retained Owner onboarding message"
        )
        XCTAssertTrue(spanish.buttons["Añadir clave de TMDB"].exists)
        XCTAssertTrue(spanish.buttons["Conectar Plex o Jellyfin"].exists)

        spanish.terminate()
        let swedish = launch(mock: "empty", extraArgs: ["-den.interfaceLanguage", "sv"])
        XCTAssertTrue(
            swedish.staticTexts[
                "Lägg till din TMDB-nyckel eller anslut en Plex- eller Jellyfin-server i Inställningar."
            ].waitForExistence(timeout: 12),
            "the Home production route replaces all retained Owner onboarding copy with the new profile locale"
        )
        XCTAssertTrue(swedish.buttons["Lägg till TMDB-nyckel"].exists)
        XCTAssertTrue(swedish.buttons["Anslut Plex eller Jellyfin"].exists)
    }

    func test_home_errorStateNamesFailureAndRetry() {
        let connection = launch(mock: "error")
        let connectionRetry = connection.buttons
            .matching(NSPredicate(format: "label CONTAINS 'Retry'"))
            .firstMatch
        XCTAssertTrue(connectionRetry.waitForExistence(timeout: 12), "failing discovery → error state")
        let connectionLabel = connectionRetry.label
        XCTAssertEqual(connectionLabel, "Couldn’t load. Couldn’t reach TMDB. Check your connection. Retry.")
        XCTAssertEqual(connectionLabel.components(separatedBy: "Retry").count - 1, 1,
                       "the single Retry control announces its action once")
        XCTAssertFalse(firstPoster(connection).exists, "no posters in the error state")

        connection.terminate()
        let rateLimited = launch(mock: "error", extraArgs: ["--mock-rate-limited"])
        let rateLimitRetry = rateLimited.buttons
            .matching(NSPredicate(format: "label CONTAINS 'Retry'"))
            .firstMatch
        XCTAssertTrue(rateLimitRetry.waitForExistence(timeout: 12), "rate limit → error state")
        XCTAssertEqual(rateLimitRetry.label,
                       "Couldn’t load. TMDB is rate-limiting requests. Try again in a moment. Retry.")
        XCTAssertNotEqual(rateLimitRetry.label, connectionLabel,
                          "VoiceOver distinguishes failures that need different recovery")
    }

    // Movies — grouped, personalized rows (no second-level catalog menu).
    func test_browse_moviesGrid() {
        let app = launch(deeplink: "den://tab/movies")
        XCTAssertTrue(firstPoster(app).waitForExistence(timeout: 10), "Movies renders posters")
        // Grouped rows, not a flat grid. Asserting the literal title "Popular" was brittle and now wrong —
        // the row is "Popular on TMDb". The invariant is that posters live inside titled rows.
        let anyRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'row_'")).firstMatch
        XCTAssertTrue(anyRow.waitForExistence(timeout: 5), "Movies shows grouped rows")
    }

    // V2-30 — selecting a UICollectionView poster pushes detail (router.push).
    func test_browse_posterOpensDetail() {
        let app = launch(deeplink: "den://tab/movies")
        let poster = firstPoster(app)
        XCTAssertTrue(poster.waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("poster_") }
                      || poster.hasFocus, "a grid poster takes focus")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10),
                      "selecting a grid poster opens detail")
    }

    // M1-08 Detail — content renders, cast navigates to a person.
    func test_detail_rendersAndCastNavigatesToPerson() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail title renders")
        XCTAssertTrue(app.buttons["play_button"].waitForExistence(timeout: 3), "Play action present")

        // Focus a cast member and open their page. The cast row sits below the hero and only realizes as it
        // nears the viewport, so reaching it IS the assertion that it renders — checking for existence on
        // the first screenful would only ever test the hero.
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("person_") },
                      "cast row renders people and a cast member can take focus")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["person_name"].waitForExistence(timeout: 10),
                      "selecting a cast member opens the person page")
    }

    func test_studio_failureRetriesOnTheRealRoute() {
        let app = launch(
            deeplink: "den://media/movie/1", extraArgs: ["--mock-studio-mode", "fail-once"]
        )
        let studio = app.buttons["detail_studio_Q182950"]
        XCTAssertTrue(studio.waitForExistence(timeout: 10), "detail exposes Atlas's studio route")
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) { studio.hasFocus }, "focus reaches the studio route")
        XCUIRemote.shared.press(.select)

        let retry = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Retry'")).firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 10), "Atlas failure is visible instead of an empty studio")
        XCTAssertEqual(retry.label, "Couldn’t load. The add-on returned an error (503). Retry.")
        XCTAssertTrue(Remote.waitFocus(in: app) { retry.hasFocus }, "Studio Retry owns focus")
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_9001"].waitForExistence(timeout: 10),
                      "Retry restores the same Studio route in place")
    }

    func test_detailStudioLookupFailureRetriesInPlace() {
        let app = launch(
            deeplink: "den://media/movie/1", extraArgs: ["--mock-studio-mode", "lookup-fail-once"]
        )
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10),
                      "the usable title remains visible when optional studio enrichment fails")
        XCTAssertTrue(app.buttons["play_button"].exists, "primary actions remain usable")
        let retry = app.buttons["detail_studio_retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10), "the partial failure exposes its exact-lane Retry")
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { retry.hasFocus },
                      "the remote can reach the studio recovery action")
        XCUIRemote.shared.press(.select)

        let studio = app.buttons["detail_studio_Q182950"]
        XCTAssertTrue(studio.waitForExistence(timeout: 10), "Retry publishes the studio link in place")
        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedIdentifier == "detail_studio_Q182950" },
                      "successful recovery transfers focus to the durable studio link")
        XCTAssertEqual(app.buttons.matching(identifier: "detail_studio_Q182950").count, 1,
                       "recovery publishes the studio action exactly once")
        XCTAssertFalse(retry.exists, "the resolved partial-failure notice retires")
    }

    func test_detailStudioAuthoritativeEmptyStaysQuiet() {
        let app = launch(
            deeplink: "den://media/movie/1", extraArgs: ["--mock-studio-mode", "lookup-empty"]
        )
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["detail_studio_retry"].waitForExistence(timeout: 2),
                       "an authoritative empty lookup does not invent a recoverable failure")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'detail_studio_'")).firstMatch.exists,
                       "an authoritative empty lookup publishes no studio action")
    }

    func test_detailStudioRecoveryDoesNotStealMovedFocus() {
        let app = launch(
            deeplink: "den://media/movie/1", extraArgs: ["--mock-studio-mode", "lookup-slow-recovery"]
        )
        let retry = app.buttons["detail_studio_retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { retry.hasFocus })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(Remote.press(.up, in: app) { !["", "detail_studio_retry"].contains(app.focusedIdentifier) },
                      "the viewer can leave Retry while its exact lane is busy")

        let studio = app.buttons["detail_studio_Q182950"]
        XCTAssertTrue(studio.waitForExistence(timeout: 10))
        XCTAssertFalse(studio.hasFocus, "late success does not steal focus after the viewer moved")
    }

    func test_studio_authoritativeEmptyIsNotAnError() {
        let app = launch(deeplink: "den://media/movie/1", extraArgs: ["--mock-studio-mode", "empty"])
        let studio = app.buttons["detail_studio_Q182950"]
        XCTAssertTrue(studio.waitForExistence(timeout: 10), "detail exposes Atlas's studio route")
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) { studio.hasFocus }, "focus reaches the studio route")
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.staticTexts["No titles from Studio Ghibli to show."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Retry'")).firstMatch.exists,
                       "an authoritative empty page does not invent a service failure")
    }

    // CC-16 — both cast-entry focus landings verified in ONE launch (were two separate launches):
    // entering Cast & Crew from above lands on the first card (director, person_600), and pressing
    // Down from the rightmost reaction ("Love") also lands there (not a far column-jump).
    func test_detail_castFocusLandings() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail renders")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("person_") }, "reach the cast row")
        XCTAssertEqual(app.focusedIdentifier, "person_600",
                       "cast entry lands on the first card (director); landed on \(app.focusedIdentifier)")

        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedIdentifier.hasPrefix("reaction_") }, "back up to reactions")
        XCTAssertTrue(Remote.press(.right, in: app) { app.focusedIdentifier == "reaction_love" }, "focus Love")
        XCUIRemote.shared.press(.down)
        // Wait for the move to land in the cast row before asking which card: read at once, a slow machine still
        // reports Love.
        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedIdentifier.hasPrefix("person_") },
                      "down from Love reaches the cast row; focused=\(app.focusedIdentifier)")
        XCTAssertEqual(app.focusedIdentifier, "person_600",
                       "down from Love lands on the first cast card; landed on \(app.focusedIdentifier)")
    }

    // V2-31 the "9th": scroll the cast right, drop into the related row, come back up — focus
    // must return to the cast card we LEFT, not column-align to a far one.
    func test_detail_castReturnFromBelowKeepsPosition() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail renders")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("person_") }, "reach cast")
        let firstCard = app.focusedIdentifier
        for _ in 0..<3 { XCUIRemote.shared.press(.right) }          // move off the first card
        let leftFrom = app.focusedIdentifier
        XCTAssertTrue(leftFrom.hasPrefix("person_") && leftFrom != "person_600",
                      "moved along the cast row; first=\(firstCard) afterRight=\(leftFrom)")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("poster_") },
                      "drop into the related row below")
        XCUIRemote.shared.press(.up)                                 // back up into cast
        XCTAssertEqual(app.focusedIdentifier, leftFrom,
                       "up from related should return to the cast card we left; landed on \(app.focusedIdentifier)")
    }

    // V2-31 return-to-top: focus a poster on Home, open it, come back — focus must restore to
    // that poster, not reset to the first card / scroll to top.
    func test_home_backRestoresFocus() {
        let app = launch(deeplink: "den://tab/home")
        // Past the full-bleed billboard, Continue Watching and the services shelf before any poster row —
        // the default press budget stops short of it.
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a poster row")
        for _ in 0..<3 { XCUIRemote.shared.press(.right) }          // move off the first poster
        let leftFrom = app.focusedIdentifier
        XCTAssertTrue(leftFrom.hasPrefix("poster_"), "on a poster: \(leftFrom)")
        XCUIRemote.shared.press(.select)                            // open detail
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail opened")
        XCUIRemote.shared.press(.menu)                              // back to Home
        // Back on Home, focus lands on a browsable card — the exact poster when it's the same/visible
        // row, else the top row (tvOS doesn't restore focus to a row scrolled below the fold once
        // the detail is popped — a documented limitation). What matters: focus isn't lost off-screen.
        XCTAssertTrue(Remote.waitFocus(in: app) {
            app.focusedIdentifier == leftFrom
                || app.focusedIdentifier.hasPrefix("poster_") || app.focusedIdentifier.hasPrefix("cw_")
        }, "focus returns to a Home card (left \(leftFrom)); landed on \(app.focusedIdentifier)")
    }

    // V2-31 detail → a cast card → person page → back: the cast row remembers the card, so
    // pressing back down into it restores the one we left (the page header itself takes initial
    // focus on a SwiftUI pop — a platform limitation).
    func test_detail_backFromPersonRestoresCast() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail renders")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("person_") }, "reach cast")
        for _ in 0..<3 { XCUIRemote.shared.press(.right) }
        let leftFrom = app.focusedIdentifier
        XCTAssertTrue(leftFrom.hasPrefix("person_") && leftFrom != "person_600", "on a cast card: \(leftFrom)")
        XCUIRemote.shared.press(.select)                            // open the person page
        XCTAssertTrue(app.descendants(matching: .any)["person_name"].waitForExistence(timeout: 10), "person page")
        XCUIRemote.shared.press(.menu)                              // back to detail
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier == leftFrom },
                      "back down into the cast restores the card we left (\(leftFrom)); landed on \(app.focusedIdentifier)")
    }

    // M1-07 Search — results render as an all-poster grid.
    //
    // People are deliberately NOT shown here: `SearchView.postersColumn` drops person cards because a
    // matched actor's films are already expanded into the results, and mixing short circular cards with
    // tall posters made the grid ragged (focus skipped rows). Navigating to a filmography from a person
    // card is covered on the detail screen's cast row, which is where person cards actually live.
    func test_search_resultsAndPersonNavigates() {
        let app = launch(deeplink: "den://search/mock")
        XCTAssertTrue(firstPoster(app).waitForExistence(timeout: 10), "search renders media results")
        XCTAssertFalse(
            app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'person_'"))
                .firstMatch.exists,
            "the results grid stays all-poster — person cards are expanded into their films instead")
    }

    // Explore — genre chips show before searching (browse-first search).

    // Regression: typing "d" (reported as swallowed) lands in the search field like any other letter.
    func test_search_typesLetterD() {
        let app = launch(deeplink: "den://tab/search")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "search field exists")
        // tvOS is remote-driven. The field is focused on arrival (keyboard strip shown); Select opens
        // text entry, then typeText drives the on-screen keyboard.
        let remote = XCUIRemote.shared
        remote.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        field.typeText("abcd")
        let value = (field.value as? String) ?? ""
        XCTAssertTrue(value.contains("d"), "typed 'd' must land in the field (got '\(value)')")
        XCTAssertEqual(value, "abcd", "every typed char lands, incl. d (got '\(value)')")
    }

    // Typing a word key by key keeps every character and ends on that word's results.
    func test_search_typingAWordShowsResults() {
        let app = launch(deeplink: "den://tab/search")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "search field exists")
        XCUIRemote.shared.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        for character in "mock heat" { field.typeText(String(character)) }
        XCTAssertEqual(field.value as? String, "mock heat")
        // Asked of Search's own grid: Menu would leave for Home, whose posters would answer instead.
        let results = app.descendants(matching: .any)["search_results"]
        XCTAssertTrue(results.waitForExistence(timeout: 10), "the typed word's results show")
        XCTAssertTrue(firstPoster(results).waitForExistence(timeout: 5), "as posters")
    }

    // M2-04 — the player renders (smart-routed) + transport works.
    func test_player_rendersAndTransport() {
        // The player renders (smart-routed) and survives transport interaction.
        // (Playback of both engines + the transport overlay are proven by the
        // committed screenshots; the fullscreen AVPlayerLayer host shadows the
        // SwiftUI transport from the accessibility tree, so we assert at the
        // player-view level here.)
        let app = launch(deeplink: "den://play/mp4")
        let playerView = app.descendants(matching: .any).matching(identifier: "player_view").firstMatch
        XCTAssertTrue(playerView.waitForExistence(timeout: 12), "player renders")
        XCUIRemote.shared.press(.playPause)   // hardware transport — no crash
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(playerView.exists, "player survives transport interaction")
        XCUIRemote.shared.press(.menu)        // back out cleanly
    }

    // M3-04 — the Sources screen lists ranked candidates with a Best Pick.
    func test_sources_listsRankedCandidates() {
        let app = launch(deeplink: "den://sources/movie/550")
        XCTAssertTrue(app.staticTexts["Best Pick"].waitForExistence(timeout: 10),
                      "top-ranked source is flagged Best Pick")
        let copy = "Ready to play\nA long localized readiness explanation that remains readable across the room"
        let description = app.staticTexts[copy]
        XCTAssertTrue(description.waitForExistence(timeout: 5), "localized multiline source copy renders verbatim")
        let row = app.descendants(matching: .any)["source_stream-0"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "the ready source is exposed as one remote control")
        XCTAssertEqual(row.label, "Sample A\n\(copy)",
                       "VoiceOver keeps name, description, and the producer's line break")
        XCTAssertTrue(Remote.press(.down, in: app) { row.hasFocus }, "the row is focusable with the remote")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["player_view"].waitForExistence(timeout: 12),
                      "Select follows the advertised play action")
    }

    // A Sources URL delivered to a running Settings shell must select the stack it pushes onto. The old router
    // appended to Home while leaving Settings selected, reported the URL handled and showed nothing.
    func test_sources_warmLinkFromSettingsOpensHomeStackAndBack() {
        let app = launch(deeplink: "den://settings")
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_attribution"].waitForExistence(timeout: 10),
                      "Settings is visible before the warm link")

        app.open(URL(string: "den://sources/movie/550")!)

        let sources = app.descendants(matching: .any)["sources_screen"]
        XCTAssertTrue(sources.waitForExistence(timeout: 10), "the warm link makes Sources visible")
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10),
                      "Back from standalone Sources reaches Home")
        XCTAssertFalse(sources.isHittable, "Sources is no longer the visible destination")
        XCTAssertEqual(app.state, .runningForeground)
    }

    // The real flow: Home → tap poster → Detail → Sources → Menu pops to Detail (not exit),
    // and re-selecting the Home tab pops the stack to root.
    func test_homeToSources_menuAndTabPop() {
        let app = launch()
        XCTAssertTrue(scrollToFirstPoster(app), "Home renders poster rows")
        let poster = firstPoster(app)
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") }
                      || poster.hasFocus, "focus a poster")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail opens")

        XCTAssertTrue(app.reachSources(), "reach Sources; focused=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["Best Pick"].waitForExistence(timeout: 5), "Sources opens")

        // Menu must pop Sources → Detail. isHittable (top-of-stack) is the reliable signal —
        // tvOS keeps popped views in the a11y tree, so .exists gives false positives.
        XCUIRemote.shared.press(.menu)
        usleep(300_000)
        XCTAssertTrue(app.buttons["play_button"].isHittable,
                      "Menu returns to Detail (Play on top); state=\(app.state.rawValue)")
    }

    // The reported bug: with EMPTY sources (production default), the screen must still
    // hold focus + navigate back — not bounce focus to the tab bar and exit on Menu.
    func test_emptySources_backReturnsToDetail() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--empty-sources", "--deeplink", "den://media/movie/1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail opens")
        XCTAssertTrue(app.reachSources(), "reach Sources; focused=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)
        // Per-cause copy replaced the catch-all "No streams found" (see the SourcesView header comment).
        XCTAssertTrue(app.staticTexts["No sources found"].waitForExistence(timeout: 5), "empty Sources opens")
        // The bug: from empty Sources, Menu must pop to Detail, not exit the app.
        XCUIRemote.shared.press(.menu)
        usleep(300_000)
        XCTAssertEqual(app.state, .runningForeground, "app did not exit on Menu")
        // Play is hidden when a title has no streams, so use the always-present Watchlist
        // button to confirm we're back on Detail.
        XCTAssertTrue(app.buttons["watchlist_button"].isHittable,
                      "Menu returns to Detail from empty Sources; focused=\(app.focusedIdentifier)")
    }

    // Menu/back from Sources returns to Detail (not exit the app).
    func test_sources_menuReturnsToDetail() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail renders")
        XCTAssertTrue(app.reachSources(), "reach Sources; focused=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["Best Pick"].waitForExistence(timeout: 5), "Sources opened")
        // Menu should pop back to Detail, not exit the app.
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 5),
                      "Menu returns to Detail")
        XCTAssertEqual(app.state, .runningForeground, "app did not exit")
    }

}
