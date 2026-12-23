import XCTest

// UI/UX flow tests (split out to keep ScreenUITests under the lint length cap).
@MainActor
extension ScreenUITests {
    // AUD-01 — Menu exits the player (a fullScreenCover doesn't dismiss on Menu by default, so the
    // player used to trap the user on every successful playback). Progress persistence is unit-tested
    // (ResumeFractionTests); the bundled sample has no mediaID to persist against.
    func test_player_exitCommandDismissesAndPersists() {
        let app = launch(deeplink: "den://play/mp4")
        let playerView = app.descendants(matching: .any).matching(identifier: "player_view").firstMatch
        XCTAssertTrue(playerView.waitForExistence(timeout: 12), "player renders")
        XCUIRemote.shared.press(.menu)   // Menu must exit
        XCTAssertTrue(playerView.waitForNonExistence(timeout: 10), "Menu dismisses the player (no trap)")
    }

    // V2-40 — a started series (seeded in-progress under --uitesting) shows a Continue hero above
    // the actions, targeting the episode to resume.
    func test_series_continueButton() {
        let app = launch(deeplink: "den://media/tv/101")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "series detail")
        let hero = app.descendants(matching: .any)["continue_hero"]
        XCTAssertTrue(hero.waitForExistence(timeout: 5), "started series shows a Continue hero")
        XCTAssertTrue(hero.label.contains("Episode 1"), "hero targets the resume episode; got \(hero.label)")
    }

    // AUD-03 — a Continue Watching card opens the title's detail page with the Continue hero already
    // focused, so watching is Home → select → select without hunting for the resume button.
    func test_cw_episodeCardOpensDetailFocusedOnContinue() {
        let app = launch(deeplink: "den://tab/home")
        let card = app.descendants(matching: .any)["cw_tv_101"]
        XCTAssertTrue(card.waitForExistence(timeout: 10), "Continue Watching episode card renders")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier == "cw_tv_101" }, "focus the CW card")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10),
                      "selecting a Continue card opens the detail page")
        // The point of the change: no extra navigation to reach the resume action.
        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedIdentifier == "continue_hero" },
                      "the Continue hero takes focus on arrival; got \(app.focusedIdentifier)")
    }

    // AUD-04 — reaction labels are legible (rendered without focus); the buttons are present.
    func test_reactionControl_labelOnFocusOnly() {
        let app = launch(deeplink: "den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail")
        XCTAssertFalse(app.staticTexts["Love"].exists, "reaction labels are hidden until focused")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("reaction_") }, "reach reactions")
        XCTAssertTrue(Remote.press(.right, in: app) { app.focusedIdentifier == "reaction_love" }, "focus Love")
        XCTAssertTrue(app.staticTexts["Love"].waitForExistence(timeout: 3), "the focused reaction names itself")
    }

    // AUD-05 — a fully-watched episode shows a watched indicator, distinct from an unwatched one.
    func test_episode_watchedIndicator() {
        let app = launch(deeplink: "den://season/tv/101/1")
        XCTAssertTrue(app.descendants(matching: .any)["episode_1"].waitForExistence(timeout: 10), "episodes")
        XCTAssertTrue(app.descendants(matching: .any)["episode_watched_2"].waitForExistence(timeout: 5),
                      "seeded fully-watched E2 shows the watched indicator")
        XCTAssertFalse(app.descendants(matching: .any)["episode_watched_1"].exists,
                       "in-progress E1 shows no watched indicator")
    }

    // AUD-06 — with Hide-Watched on, Home shows an active-filter affordance.
    // The persistent "Hiding watched" banner this used to assert was deliberately removed in 2850f68 as
    // redundant with the Settings → Content toggle. What survived is the *contextual* escape hatch, shown
    // only when the filter would otherwise leave Home blank — and that condition is
    // `HomeModel.isFilteredToEmpty`, covered exhaustively by `HideWatchedUXTests` in DenLogicTests. Driving
    // it from the UI would need a seed where every mock title is watched, which buys nothing over the unit
    // test, so the assertion lives there rather than here.

    // AUD-13 — playing an inline episode with no source shows a notice (it used to fail silently).
    func test_episode_noSourceNotice() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--empty-sources", "--deeplink", "den://season/tv/101/1"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["episode_1"].waitForExistence(timeout: 10), "episodes")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier == "episode_1" }, "focus episode 1")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["episode_no_source_notice"].waitForExistence(timeout: 5),
                      "a no-source play surfaces a notice")
    }

    // Series detail shows seasons as tabs with the selected season's episodes inline.
    func test_detail_seriesSeasonTabs() {
        let app = launch(deeplink: "den://media/tv/101")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "series detail")
        XCTAssertTrue(app.descendants(matching: .any)["season_tabs"].waitForExistence(timeout: 5), "season tabs render")
        // Episodes are below the tabs — focus down to bring them on-screen.
        var shown = false
        for _ in 0..<8 where !shown {
            if app.descendants(matching: .any)["episode_1"].exists { shown = true; break }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(shown, "the selected season's episodes show inline")
    }

    // Genre browse pages in more results as you scroll (infinite). The mock genre returns distinct
    // items per page (1020.. on page 1, 1040.. on page 2), so a second-page poster only exists once
    // scrolling to the tail has triggered the next load.
    private func openFirstGenre(_ app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].waitForExistence(timeout: 10), "genre bar")
        XCTAssertTrue(app.focusFirstCategory(), "focus a category in the rail")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1020"].waitForExistence(timeout: 10),
                      "the genre's first page loads")
    }

    func test_explore_genrePagesInfinitely() {
        let app = launch(deeplink: "den://tab/search")
        openFirstGenre(app)
        // Opening a genre loads TWO pages up front (ids 1020…1059), so page 2 is not the boundary any
        // more — page 3 (1060..) is what only arrives by scrolling to the tail.
        XCTAssertFalse(app.descendants(matching: .any)["poster_movie_1060"].exists, "page 3 not loaded yet")
        // Move RIGHT off the category rail into the poster grid, then scroll down — paging in page 3
        // (ids 1060..) as the tail comes into view.
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedIdentifier.hasPrefix("poster_") }, "into the grid")
        var paged = false
        for _ in 0..<50 where !paged {
            XCUIRemote.shared.press(.down)
            usleep(120_000)
            if app.descendants(matching: .any)["poster_movie_1060"].exists { paged = true }
        }
        XCTAssertTrue(paged, "scrolling to the tail pages in the next set of results")
    }

    func test_explore_categoryRailStaysVisibleInGenre() {
        let app = launch(deeplink: "den://tab/search")
        openFirstGenre(app)
        // The category rail persists once you're in a genre, so you can switch categories without backing out.
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].exists, "the category rail stays visible")
    }

    func test_explore_retryReachableFromLowCategory() {
        let app = launch(deeplink: "den://tab/search", mock: "error")
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].waitForExistence(timeout: 10), "rail")
        XCTAssertTrue(app.focusFirstCategory(), "focus a category")
        // Move to a category LOW in the rail (Fantasy, id 14 — well below the centred error area).
        XCTAssertTrue(Remote.press(.down, in: app, max: 14) { app.focusedIdentifier == "genre_chip_14" }, "focus Fantasy")
        // Its load fails (error mode); Right must reach the full-area Retry control, not get stuck because
        // a centred button sits at a different height.
        XCTAssertTrue(app.descendants(matching: .any)["state_error"].waitForExistence(timeout: 5),
                      "the focused category publishes its error action")
        XCTAssertTrue(Remote.press(.right, in: app, max: 6) {
            app.focusedIdentifier == "state_error" || app.focusedLabel.contains("Retry")
        }, "Right from a low category reaches the Retry control; landed on \(app.focusedIdentifier)")
    }

    func test_explore_leftReturnsToActiveCategory() {
        let app = launch(deeplink: "den://tab/search")
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].waitForExistence(timeout: 10), "rail")
        XCTAssertTrue(app.focusFirstCategory(), "focus the first category")
        // Open a specific, non-first category (Drama, id 18) so "active" differs from "geometrically nearest".
        XCTAssertTrue(Remote.press(.down, in: app, max: 6) { app.focusedIdentifier == "genre_chip_18" }, "focus Drama")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1020"].waitForExistence(timeout: 10), "its posters")
        // Into the grid, down a few rows, then Left — must return to the ACTIVE category, not the nearest.
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedIdentifier.hasPrefix("poster_") }, "into the grid")
        for _ in 0..<6 { XCUIRemote.shared.press(.down); usleep(110_000) }
        XCTAssertTrue(Remote.press(.left, in: app, max: 4) { app.focusedIdentifier == "genre_chip_18" },
                      "Left returns to the active category (Drama); landed on \(app.focusedIdentifier)")
    }

    func test_explore_bottomKeepsFocusInGrid() {
        let app = launch(deeplink: "den://tab/search")
        openFirstGenre(app)
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedIdentifier.hasPrefix("poster_") }, "into the grid")
        // Drive to the very bottom (the mock genre exhausts after 5 pages).
        for _ in 0..<40 { XCUIRemote.shared.press(.down); usleep(110_000) }
        // At the bottom, Down must keep focus on a poster — not escape to the rail or wrap to the top.
        XCUIRemote.shared.press(.down); usleep(250_000)
        XCTAssertTrue(app.focusedIdentifier.hasPrefix("poster_"),
                      "Down at the grid bottom stays on a poster; landed on \(app.focusedIdentifier)")
    }

    func test_explore_railScrollsToLastCategory() {
        let app = launch(deeplink: "den://tab/search")
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].waitForExistence(timeout: 10), "rail")
        XCTAssertTrue(app.focusFirstCategory(), "focus a category")
        // The real genre list (13 movie genres + 3 scope rows) overflows the screen — pressing down to
        // the LAST category only works if the rail scrolls internally (it was clipped before this fix).
        XCTAssertTrue(Remote.press(.down, in: app, max: 24) { app.focusedIdentifier == "genre_chip_99" },
                      "the last category is reachable — the rail scrolls to its bottom items")
    }

    func test_explore_leftFromGridReturnsToRail() {
        let app = launch(deeplink: "den://tab/search")
        openFirstGenre(app)
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedIdentifier.hasPrefix("poster_") }, "into the grid")
        // Scrolled into the posters, pressing LEFT jumps back to the filter rail (a category or the
        // scope tabs at its top).
        XCTAssertTrue(Remote.press(.left, in: app, max: 4) {
            app.focusedIdentifier.hasPrefix("genre_chip_") || ["All", "Movies", "Series"].contains(app.focusedLabel)
        }, "Left from the poster grid returns to the filter rail")
    }

    func test_explore_defaultRecommendations() {
        let app = launch(deeplink: "den://tab/search")
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1"].waitForExistence(timeout: 10),
                      "Search opens on recommendations across all — never a blank screen")
    }

    func test_explore_focusCategoryLoadsPosters() {
        let app = launch(deeplink: "den://tab/search")
        XCTAssertTrue(app.descendants(matching: .any)["search_scope_all"].waitForExistence(timeout: 10), "rail")
        XCTAssertTrue(app.focusFirstCategory(), "focus a category in the rail")
        // Select-on-focus: just landing on a category fills the grid (no click).
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1020"].waitForExistence(timeout: 5),
                      "focusing a category fills the grid without a click")
    }

    func test_explore_menuDeselectsGenre() {
        let app = launch(deeplink: "den://tab/search")
        openFirstGenre(app)
        XCUIRemote.shared.press(.menu)   // Menu deselects the category → back to recommendations, not out of Search
        XCTAssertTrue(app.descendants(matching: .any)["poster_movie_1"].waitForExistence(timeout: 5),
                      "Menu deselects the category and returns recommendations, still on Search")
        XCUIRemote.shared.press(.menu)   // on the default feed there is nothing to deselect → the shell's back
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10),
                      "Menu on the default suggestions feed leaves Search for Home instead of reloading it")
    }

    func test_episode_upcomingShowsAirDateAndOverview() {
        let app = launch(deeplink: "den://season/tv/101/1")
        // Episode 2 is unreleased (mock air date in 2999) and already watched in the UI seed. Neither
        // release nor watch state is a spoiler mask: the release notice and real synopsis must coexist.
        var shown = false
        for _ in 0..<8 where !shown {
            if app.descendants(matching: .any)["episode_airdate_2"].exists { shown = true; break }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(shown, "an unreleased episode shows its air date")
        let overview = app.descendants(matching: .any)["episode_overview_2"]
        XCTAssertTrue(overview.exists, "an unreleased watched episode keeps its overview visible")
        XCTAssertEqual(overview.label, "More mock.")
    }

    func test_episode_upcomingNotPlayable() {
        let app = launch(deeplink: "den://season/tv/101/1")
        assertUnairedEpisodeReleasesPlay(app, caller: "the pushed season screen",
                                         noticeID: "episode_no_source_notice")
    }

    func test_detail_upcomingEpisodeDoesNotBlockAiredEpisode() {
        let app = launch(deeplink: "den://media/tv/101")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "series detail")
        assertUnairedEpisodeReleasesPlay(app, caller: "the inline detail season", noticeID: "detail_notice")
    }

    /// Both season callers render `SeasonEpisodeList`; keep the journey against that real shared list. The mock
    /// source provider returns playable streams for every request, so the air-date refusal (and absence of a
    /// player) also establishes that the future coordinate never reached source resolution.
    private func assertUnairedEpisodeReleasesPlay(_ app: XCUIApplication, caller: String, noticeID: String) {
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier == "episode_2" },
                      "focus the unaired episode through \(caller)")
        // Rest past the row's one-second dwell gate. The episode is centuries beyond the early-release
        // window, so selecting it must still refuse immediately instead of waiting on source resolution.
        usleep(1_500_000)
        XCUIRemote.shared.press(.select)
        let notice = app.descendants(matching: .any)[noticeID]
        XCTAssertTrue(notice.waitForExistence(timeout: 3),
                      "an unaired episode surfaces its air date instead of a resolving spinner")
        XCTAssertTrue(notice.label.hasPrefix("Airs "), "the refusal names the future air date: \(notice.label)")
        let player = app.descendants(matching: .any)["player_view"]
        XCTAssertFalse(player.exists, "the future episode does not request the mock's playable source")
        // The refused press must release the list's busy claim: another episode still plays afterwards.
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedIdentifier == "episode_1" }, "focus episode 1")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(player.waitForExistence(timeout: 10),
                      "an aired episode plays after an unaired one was pressed through \(caller)")
    }

    func test_episode_checkForSourcesAgain() {
        let app = launch(deeplink: "den://season/tv/101/1")
        XCTAssertTrue(app.descendants(matching: .any)["episode_1"].waitForExistence(timeout: 10), "episode present")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier == "episode_1" }, "focus episode 1")
        XCUIRemote.shared.press(.select, forDuration: 1.2)
        let recheck = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Check for sources again")).firstMatch
        XCTAssertTrue(recheck.waitForExistence(timeout: 3), "the episode's menu offers to check again")
        // tvOS exposes the context-menu label as a nested image whose focus state is never reported. The
        // first action is Sources, so one Down reaches Recheck; the unique Found notice below proves it ran.
        XCUIRemote.shared.press(.down)
        XCUIRemote.shared.press(.select)
        let notice = app.descendants(matching: .any)["episode_no_source_notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "the outcome is said")
        XCTAssertTrue(notice.label.hasPrefix("Found"), "the mock episode has sources: \(notice.label)")
    }

    func test_detail_seasonTabsShowAllSeasons() {
        let app = launch(deeplink: "den://media/tv/101")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "series detail")
        XCTAssertTrue(app.descendants(matching: .any)["season_tabs"].waitForExistence(timeout: 5), "season tabs render")
        // The full-width segmented Picker exposes every season segment (the last one included).
        XCTAssertTrue(app.descendants(matching: .any)["Season 8"].waitForExistence(timeout: 5), "the last season is present")
    }

    // UX-08 — the TMDB status row uses an icon + text (not colour alone).
    func test_settings_tmdbStatusHasIcon() {
        let app = launch(deeplink: "den://settings")
        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 10), "Settings root")
        // The TMDB status is in the Discovery section, below the fold — scroll it into view.
        var shown = false
        for _ in 0..<12 where !shown {
            if app.descendants(matching: .any)["tmdb_status"].exists
                || app.descendants(matching: .any)["Connected"].exists { shown = true; break }
            XCUIRemote.shared.press(.down)
            _ = app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 1)   // settle
        }
        XCTAssertTrue(shown, "the TMDB status renders as an icon+text label (Connected)")
    }

    // UX-07 — parental controls are reachable and their maturity ceiling is on-screen, not buried.
    // They live on their OWN Settings screen (`SettingsRoute.parentalControls`), not inside Advanced —
    // Advanced now holds only Appearance / Backend / Diagnostics.
    func test_settings_parentalControlsSurfaced() {
        let app = launch(deeplink: "den://settings/parentalControls")
        let maturity = app.descendants(matching: .any)["maturity_none"]
        XCTAssertTrue(maturity.waitForExistence(timeout: 10), "parental controls render")
        XCTAssertTrue(maturity.isHittable, "the maturity ceiling is on-screen, not below the fold")
    }

    // UX-03 — code login (Quick Connect / Plex PIN) sits above the manual credential form.
    func test_addServer_codeLoginIsPrimary() {
        let app = launch(deeplink: "den://settings/servers")
        let quick = app.descendants(matching: .any)["quick_connect_button"]
        let connect = app.descendants(matching: .any)["connect_server_button"]
        XCTAssertTrue(quick.waitForExistence(timeout: 10), "code-login action present")
        XCTAssertTrue(connect.waitForExistence(timeout: 3), "manual connect present")
        XCTAssertLessThan(quick.frame.minY, connect.frame.minY, "code login is above the manual form")
    }

    // UX-02 — the no-key Home empty state offers a button that opens the TMDB-key screen
    // (was a dead-end text message).
    func test_home_emptyState_actionOpensKey() {
        let app = launch(mock: "empty")
        XCTAssertTrue(app.staticTexts["Nothing here"].waitForExistence(timeout: 12), "empty Home renders")
        var opened = false
        for _ in 0..<5 where !opened {
            XCUIRemote.shared.press(.select)
            if app.descendants(matching: .any)["tmdb_key_screen"].waitForExistence(timeout: 1) { opened = true; break }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(opened, "the empty-state action opens the TMDB key screen; focus=\(app.focusedIdentifier)")
    }

    // UX-02 — empty Sources offers a button that opens Plugins (was a text-only hint).
    func test_sources_emptyOpensPlugins() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--empty-sources", "--deeplink", "den://sources/movie/1"]
        app.launch()
        // The catch-all "No streams found" was replaced by per-cause copy; this is the plugins-returned-
        // nothing case (see the SourcesView header comment).
        XCTAssertTrue(app.staticTexts["No sources found"].waitForExistence(timeout: 10), "empty Sources")
        var opened = false
        for _ in 0..<5 where !opened {
            XCUIRemote.shared.press(.select)
            if app.descendants(matching: .any)["plugins_screen"].waitForExistence(timeout: 1) { opened = true; break }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(opened, "Open Plugins opens the Plugins screen; focus=\(app.focusedIdentifier)")
    }

    // UI-03 — the Watchlist grid keeps the exact focused card after a detail pop.
    func test_watchlist_backRestoresFocus() {
        let app = launch(deeplink: "den://tab/watchlist", extraArgs: ["--watchlist-layout"])
        // Watchlist's own heading: "Continue Watching" is on Home too, so it could answer before Watchlist showed.
        XCTAssertTrue(app.staticTexts["watchlist_title"].waitForExistence(timeout: 10), "watchlist renders")
        // Down to the Watched GRID, past Continue Watching and the two saved rows. Those rows hold one
        // card each, so stopping on one of them leaves nothing to the right and no second card to return
        // to — the grid is the only surface with the neighbour this test needs.
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) {
            app.focusedIdentifier == "poster_movie_2"
        }, "reach the Watched grid; focus=\(app.focusedIdentifier)")
        XCTAssertTrue(Remote.press(.right, in: app, max: 3) {
            app.focusedIdentifier == "poster_tv_202"
        }, "move to a non-first collection card")
        let leftFrom = app.focusedIdentifier
        XCTAssertEqual(leftFrom, "poster_tv_202", "on a non-first Watchlist grid card")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail opens")
        XCUIRemote.shared.press(.menu)                              // back to the watchlist
        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedIdentifier == leftFrom },
                      "back restores the card we left (\(leftFrom)); landed on \(app.focusedIdentifier)")
    }

    // Readiness: a source that has to be downloaded first must SAY so before you press it — and when
    // nothing is ready, the list has to say that too, since a per-row chip can't say "and so is every
    // other one". Driven by `--uncached-sources`, which makes the mock report every source as not cached.
    func test_uncachedSources_announceTheWait() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--uncached-sources", "--deeplink", "den://media/movie/1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail opens")
        // The detail page warns before you ever open the picker — Play here starts with a download.
        XCTAssertTrue(app.descendants(matching: .any)["detail_all_uncached"].waitForExistence(timeout: 10),
                      "detail warns that Play needs preparing")
        XCTAssertTrue(app.staticTexts["Needs preparing — strong availability"].exists,
                      "in plain words, naming the best tier among the sources to prepare (Fair, Strong, Weak)")
        XCTAssertNotEqual(app.buttons["play_button"].label, "Not available to play right now",
                          "a source that can be prepared still offers Play")
        // And offers to start that download from here. A series had "Download Season" and a movie had
        // nothing — the only way to fetch a film ahead of time was to hold Select on a Sources row, which
        // is not where anyone looks.
        XCTAssertTrue(app.descendants(matching: .any)["movie_download_button"].waitForExistence(timeout: 5),
                      "a movie whose sources all download first offers a Download button")
        XCTAssertTrue(app.reachSources(), "reach Sources; focused=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["sources_all_uncached"].waitForExistence(timeout: 5),
                      "the picker says nothing here is ready yet")
        XCTAssertTrue(app.staticTexts["Downloads first"].firstMatch.exists,
                      "and each row is marked, so the wait is known before pressing")
        let fair = app.descendants(matching: .any)["source_availability_fair"].firstMatch
        XCTAssertTrue(fair.exists, "each row shows its availability tier")
        XCTAssertEqual(fair.label, "Availability: Fair")
        XCTAssertTrue(app.descendants(matching: .any)["source_availability_strong"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["source_availability_weak"].firstMatch.exists)
    }

    // When no source can be delivered at all (`unavailable`, no action), Play must not promise playback: the
    // button says so instead, keeps focus where Play was, and opens the Sources list. Driven by
    // `--undeliverable-sources`.
    func test_undeliverableSources_replacePlay() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--undeliverable-sources", "--deeplink", "den://media/movie/1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail opens")
        let play = app.buttons["play_button"]
        XCTAssertTrue(play.waitForExistence(timeout: 10), "the primary button is there")
        let says = NSPredicate(format: "label == %@", "Not available to play right now")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: says, evaluatedWith: play)], timeout: 10), .completed,
                       "Play reads as unavailable once the sources resolve; label=\(play.label)")
        XCTAssertFalse(app.descendants(matching: .any)["detail_all_uncached"].exists,
                       "no 'needs preparing' promise when nothing can be prepared")
        // A fresh Detail starts focus on the tab bar; walk down to the actions row and to the primary button.
        _ = Remote.press(.down, in: app) { app.focusedIdentifier.hasSuffix("_button") }
        XCTAssertTrue(app.focusedIdentifier == "play_button"
                      || Remote.press(.left, in: app) { app.focusedIdentifier == "play_button" },
                      "the button stays focusable where Play was; focused=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["sources_screen"].waitForExistence(timeout: 5),
                      "it opens the Sources list, which says each source's readiness")
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 5), "Menu pops back to the title")
    }
}
