import XCTest
// swiftlint:disable file_length

@MainActor
// The production-root journey shares launch/navigation helpers across its compact and regular-layout checks.
// swiftlint:disable:next type_body_length
final class MobileSmokeUITests: XCTestCase {
    private struct MetadataLayoutCase {
        let layout: ProductionLayout
        let language: String?
        let accessibilityText: Bool
        let typeLabel: String
    }

    private struct RecoveryExpectation {
        let mode: String
        let language: String
        let title: String
        let message: String
        let done: String
        let primary: String?
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testServiceHeroLoadingNarrationLocalizesMountedAccessibilityTree() {
        let expectations = [
            "en": "Loading featured titles on Mock+",
            "es": "Cargando títulos destacados en Mock+",
            "sv": "Läser in utvalda titlar på Mock+",
        ]

        for language in ["en", "es", "sv"] {
            let app = XCUIApplication()
            app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
            app.launchArguments += [
                "--uitesting", "--mobile-service-hero-loading-smoke", "Mock+", language,
                "-ApplePersistenceIgnoreState", "YES",
            ]
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

            let expected = expectations[language]!
            let loading = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", expected)).firstMatch
            XCTAssertTrue(loading.waitForExistence(timeout: 5), language)
            XCTAssertEqual(loading.label, expected)
            app.terminate()
        }
    }

    func testProductionRootCompactUsesRealTabShell() {
        let app = launchProduction(.compact)
        assertProductionHome(in: app)
        XCTAssertFalse(app.descendants(matching: .any)["mobile_sidebar_settings"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_tab_search"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["mobile_tab_library"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_tab_watchlist"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["mobile_home_search"].exists)
        XCTAssertEqual(app.tabBars.count, 0, "the hidden native TabView bar must not sit behind Den navigation")

        selectProductionTab("search", label: "Search", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        assertSearchFieldClearsNavigation(in: app)
        let allScope = app.buttons["mobile_search_scope_tab_all"]
        XCTAssertTrue(allScope.exists)
        XCTAssertGreaterThanOrEqual(allScope.frame.height, 44)

        selectProductionTab("movies", label: "Movies", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_browse_movies"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Movies"].exists)

        selectProductionTab("series", label: "Series", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_browse_series"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Series"].exists)

        selectProductionTab("watchlist", label: "Watchlist", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_library_watchlist"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Watchlist · 4"].waitForExistence(timeout: 5))

        selectProductionTab("settings", label: "Settings", in: app)
        assertProductionSettings(in: app)
    }

    func testProductionBrowseRetryButtonStartsAndSettlesRealLoad() {
        let app = launchProduction(.compact, browseRetryDelay: true)
        selectProductionTab("movies", label: "Movies", in: app)
        let retry = app.descendants(matching: .any)["mobile_browse_retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertEqual(retry.value as? String, "0")

        retry.tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 5),
                      "the deterministic failed retry must settle back to an actionable failure")
        let settled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "1"), object: retry
        )
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed,
                       "the real button must advance and settle the production retry task")
    }

    func testProductionCategoryFirstPageFailureShowsReasonAndRetryThenPublishesCards() {
        let app = launchProduction(
            .compact, discoveryFault: "category-page-one", initialSection: "movies"
        )
        selectProductionTab("movies", label: "Movies", in: app)
        let browse = app.scrollViews["mobile_browse_movies"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10))
        // A library without taste heads the tab with the explore genres, Action first (`BrowseCatalog.genreRows`).
        let retry = app.descendants(matching: .any)["mobile_browse_category_retry_genre-28"]
        reveal(retry, in: app)
        XCTAssertTrue(retry.label.contains("Couldn’t load this row"))
        XCTAssertTrue(retry.label.contains("discovery service didn’t answer"))
        XCTAssertTrue(retry.label.contains("Retry"))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_title_movie_701"].exists)

        retry.tap()

        XCTAssertTrue(app.descendants(matching: .any)["mobile_title_movie_701"].waitForExistence(timeout: 5))
        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
    }

    func testProductionGenuineEmptyCategoryStaysQuietAndDoesNotBlockLaterRows() {
        let app = launchProduction(
            .compact, discoveryFault: "category-empty", initialSection: "movies"
        )
        selectProductionTab("movies", label: "Movies", in: app)
        let browse = app.scrollViews["mobile_browse_movies"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10))

        reveal(app.descendants(matching: .any)["mobile_title_movie_710"], in: app)

        XCTAssertFalse(app.descendants(matching: .any)["mobile_browse_category_retry_genre-28"].exists)
    }

    func testProductionCategoryAppendFailureRetainsCardsAndRetriesExactPageWithoutDuplicates() {
        let app = launchProduction(
            .compact, discoveryFault: "category-page-two", initialSection: "movies"
        )
        selectProductionTab("movies", label: "Movies", in: app)
        let browse = app.scrollViews["mobile_browse_movies"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10))
        let retry = app.descendants(matching: .any)["mobile_browse_category_retry_genre-28"]
        reveal(retry, in: app)
        let first = browse.descendants(matching: .any).matching(identifier: "mobile_title_movie_701")
        let retainedCount = first.count
        XCTAssertGreaterThan(retainedCount, 0, "the failed append must retain the first page")

        retry.tap()

        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        XCTAssertEqual(first.count, retainedCount,
                       "the overlapping retry page must not duplicate any retained presentation")
        XCTAssertTrue(browse.descendants(matching: .any)["mobile_title_movie_703"].waitForExistence(timeout: 5))
    }

    func testProductionHomeSparseCategoryFailureRetainsPrefixAndRetriesExactPage() {
        let app = launchProduction(.compact, discoveryFault: "category-page-two")
        let home = app.scrollViews["mobile_home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        let retry = app.descendants(matching: .any)["mobile_home_category_retry_genre-28-movie"]
        let first = home.descendants(matching: .any).matching(identifier: "mobile_title_movie_701")
        revealCard(first.firstMatch, withRetry: retry, in: app)
        XCTAssertEqual(first.count, 1, "Home must publish the successful prefix before page two fails")

        retry.tap()

        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        reveal(first.firstMatch, in: app, scrolling: home)
        XCTAssertEqual(first.count, 1, "the exact-page retry must not duplicate the retained prefix")
        XCTAssertTrue(home.descendants(matching: .any)["mobile_title_movie_703"].waitForExistence(timeout: 5))
    }

    func testProductionHomeCuratedFailureRetainsCardsAndRetriesExactPage() {
        assertProductionHomeCuratedRetry(layout: .compact)
    }

    func testProductionHomeCuratedFailureRetryRemainsReachableInRegularLayout() {
        assertProductionHomeCuratedRetry(layout: .regular)
    }

    func testProductionDetailContinuationFailureRetainsRowAndHasReachableRetry() {
        let app = launchProduction(.compact, discoveryFault: "detail-recommendations-page-two")
        openProductionDetail(in: app)
        let retry = app.descendants(matching: .any)["mobile_detail_more_like_this_retry"]
        reveal(retry, in: app)
        let retained = app.descendants(matching: .any).matching(identifier: "mobile_title_movie_701")
        XCTAssertEqual(retained.count, 1)
        XCTAssertTrue(retry.label.contains("Couldn’t load more"))
        XCTAssertTrue(retry.label.contains("Retry"))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_detail_optional_retry"].exists,
                       "the cursor-owned failure must have exactly one retry notice")

        retry.tap()

        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_detail_optional_retry"].exists,
                       "recovery must not leave a stale full-fanout warning")
        XCTAssertEqual(retained.count, 1, "the retry must append instead of rebuilding the retained page")
        XCTAssertTrue(app.descendants(matching: .any)["mobile_title_movie_703"].waitForExistence(timeout: 5))
    }

    func testProductionDetailFailureCannotOutliveCurrentProfileAuthority() {
        let app = launchProduction(
            .compact, policyReplacement: true, discoveryFault: "detail-recommendations-page-two"
        )
        openProductionDetail(in: app)
        let retry = app.descendants(matching: .any)["mobile_detail_more_like_this_retry"]
        reveal(retry, in: app)

        app.buttons["mobile_policy_restrict"].tap()

        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail_policy_restricted"].waitForExistence(timeout: 5))
    }

    func testMalformedMediaURLStaysAliveAndRecoversToEmptySearch() {
        let app = launchProduction(
            .compact,
            incomingURL: "den://media?type=movie&id=1&id=2&title=Wrong"
        )

        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_detail"].exists)
        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "Movies, series, moods…")
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testEveryPageReservesSpaceAboveBottomNavigation() {
        let app = launchProduction(.compact)
        selectProductionTab("settings", label: "Settings", in: app)
        assertProductionSettings(in: app)

        let finalControl = reveal(app.buttons["Terms of Use"], in: app)
        let navigationItem = app.descendants(matching: .any)["mobile_tab_settings"]
        XCTAssertTrue(navigationItem.exists)
        XCTAssertLessThanOrEqual(finalControl.frame.maxY, navigationItem.frame.minY - 8)
    }

    func testSearchFieldDoesNotOverlapBottomNavigation() {
        let app = launchProduction(.compact)
        selectProductionTab("search", label: "Search", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        assertSearchFieldClearsNavigation(in: app)
    }

    func testMountedSearchAndDetailFailClosedAndRecoverAfterSameProfilePolicyReplacement() {
        let app = launchProduction(.compact, policyReplacement: true)
        selectProductionTab("search", label: "Search", in: app)
        let search = app.textFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Production Fixture Movie 1")
        let searchCard = app.descendants(matching: .any)["mobile_title_movie_550"]
        XCTAssertTrue(searchCard.waitForExistence(timeout: 5))

        app.buttons["mobile_policy_restrict"].tap()
        XCTAssertFalse(searchCard.waitForExistence(timeout: 1),
                       "Search must remove the old-policy accessibility element in the replacement render")
        app.buttons["mobile_policy_allow"].tap()
        XCTAssertTrue(searchCard.waitForExistence(timeout: 5))

        searchCard.tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))
        app.buttons["mobile_policy_restrict"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail_policy_restricted"]
            .waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["mobile_play_here"].exists)
        app.buttons["mobile_policy_allow"].tap()
        XCTAssertTrue(app.buttons["mobile_play_here"].waitForExistence(timeout: 5))
    }

    func testSearchExposesFacetsAndPeoplePath() {
        let app = launchProduction(.compact)
        selectProductionTab("search", label: "Search", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Search category, Titles"].exists)
        XCTAssertTrue(app.buttons["mobile_search_scope_tab_all"].exists)
        XCTAssertTrue(app.buttons["mobile_search_scope_tab_movies"].exists)
        XCTAssertTrue(app.buttons["mobile_search_scope_tab_series"].exists)
        XCTAssertTrue(app.buttons["Filters"].exists)
        app.buttons["mobile_search_scope_tab_movies"].tap()
        XCTAssertTrue(app.buttons["mobile_search_scope_tab_movies"].isSelected)
        let mood = app.buttons["mobile_search_facet_mood-mind-bending"]
        XCTAssertTrue(mood.exists)
        mood.tap()
        XCTAssertTrue(app.buttons["Remove Mind-Bending filter"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Filters 1"].exists)
        let more = app.buttons["Filters 1"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_search_filter_sheet"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Moods"].exists)
        // The sheet opens at its medium detent and lays its groups out lazily, so later groups mount as it scrolls.
        // The scroll view is identified by its first heading, which scrolls away, so drag within its frame as
        // measured now rather than re-resolving it by content.
        let sheetFrame = app.scrollViews.containing(.staticText, identifier: "Moods").element.frame
        func scrollSheet() {
            let window = app.windows.firstMatch
            let x = sheetFrame.midX / window.frame.width
            window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: (sheetFrame.maxY - 80) / window.frame.height))
                .press(
                    forDuration: 0.05,
                    thenDragTo: window.coordinate(withNormalizedOffset: CGVector(
                        dx: x, dy: (sheetFrame.minY + 120) / window.frame.height
                    ))
                )
        }
        for _ in 0..<6 where !app.staticTexts["Genres"].exists { scrollSheet() }
        XCTAssertTrue(app.staticTexts["Genres"].exists)
        for _ in 0..<6 where !app.staticTexts["Languages"].exists { scrollSheet() }
        XCTAssertTrue(app.staticTexts["Languages"].exists)
        for _ in 0..<6 where !app.staticTexts["Countries"].exists { scrollSheet() }
        XCTAssertTrue(app.staticTexts["Countries"].exists)
        app.buttons["Close"].tap()

        app.buttons["Search category, Titles"].tap()
        let people = app.buttons["People"].firstMatch
        XCTAssertTrue(people.waitForExistence(timeout: 5))
        people.tap()
        XCTAssertTrue(app.textFields["Search people"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["mobile_search_scope_tab_all"].exists)
        XCTAssertFalse(app.buttons["Filters"].exists)
        XCTAssertTrue(app.staticTexts["Find people"].exists)
    }

    func testSpanishProductionNavigationAndSearchUseProfileLocale() {
        let app = launchProduction(.compact, language: "es")

        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_home"].label, "Inicio")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_search"].label, "Buscar")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_movies"].label, "Películas")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_series"].label, "Series")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_watchlist"].label, "Mi lista")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_settings"].label, "Ajustes")

        let home = app.scrollViews["mobile_home"]
        XCTAssertTrue(home.staticTexts["Seguir viendo"].waitForExistence(timeout: 5))
        XCTAssertTrue(home.staticTexts["Mi lista"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mobile_title_movie_550"].label.contains("En Mi lista"))

        selectProductionTab("search", label: "Buscar", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        let searchField = app.textFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        XCTAssertEqual(
            searchField.value as? String,
            "Películas, series, estados de ánimo…"
        )
        XCTAssertEqual(app.buttons["mobile_search_scope_tab_all"].label, "Todo")
        XCTAssertEqual(app.buttons["mobile_search_scope_tab_movies"].label, "Películas")
        XCTAssertEqual(app.buttons["mobile_search_scope_tab_series"].label, "Series")
        XCTAssertTrue(app.buttons["Filtros"].exists)

        app.buttons["mobile_search_scope_tab_movies"].tap()
        XCTAssertEqual(app.buttons["mobile_search_facet_genre-28"].label, "Acción")
    }

    func testSwedishProductionNavigationHomeAndSearchUseProfileLocale() {
        let app = launchProduction(.compact, language: "sv")

        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_home"].label, "Hem")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_search"].label, "Sök")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_movies"].label, "Filmer")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_series"].label, "Serie")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_watchlist"].label, "Min lista")
        XCTAssertEqual(app.descendants(matching: .any)["mobile_tab_settings"].label, "Inställningar")

        let home = app.scrollViews["mobile_home"]
        XCTAssertTrue(home.staticTexts["Fortsätt titta"].waitForExistence(timeout: 5))
        XCTAssertTrue(home.staticTexts["Min lista"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mobile_title_movie_550"].label.contains("I Min lista"))

        selectProductionTab("search", label: "Sök", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["mobile_search_scope_tab_all"].label, "Alla")
        XCTAssertEqual(app.buttons["mobile_search_scope_tab_movies"].label, "Filmer")
        XCTAssertEqual(app.buttons["mobile_search_scope_tab_series"].label, "Serie")
        XCTAssertTrue(app.buttons["Filter"].exists)
    }

    func testContinueWatchingDoesNotReserveAnEmptyBlock() {
        let app = launchProduction(.compact)
        let continueCard = app.buttons["mobile_title_movie_554"]
        let watchlistHeading = app.scrollViews["mobile_home"].staticTexts["Watchlist"]
        XCTAssertTrue(continueCard.waitForExistence(timeout: 5))
        XCTAssertTrue(watchlistHeading.waitForExistence(timeout: 5))

        let gap = watchlistHeading.frame.minY - continueCard.frame.maxY
        XCTAssertGreaterThanOrEqual(gap, 20)
        XCTAssertLessThanOrEqual(gap, 45)
    }

    func testCompactPosterGridsUseTwoEqualWholeColumns() {
        let app = launchProduction(.compact)
        selectProductionTab("watchlist", label: "Watchlist", in: app)

        let first = app.descendants(matching: .any)["mobile_title_movie_550"]
        let second = app.descendants(matching: .any)["mobile_title_movie_551"]
        let third = app.descendants(matching: .any)["mobile_title_movie_552"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        reveal(third, in: app, scrolling: app.scrollViews["mobile_library_watchlist"])
        XCTAssertEqual(first.frame.width, second.frame.width, accuracy: 1)
        XCTAssertEqual(first.frame.minY, second.frame.minY, accuracy: 1)
        XCTAssertEqual(first.frame.minX, third.frame.minX, accuracy: 1)
        XCTAssertGreaterThan(third.frame.minY, first.frame.maxY)
    }

    func testBillboardSwipePagesToNextTitle() {
        let app = launchProduction(.compact)
        let billboard = app.collectionViews["mobile_billboard"]
        XCTAssertTrue(billboard.waitForExistence(timeout: 5))
        let original = billboard.value as? String

        billboard.swipeLeft()

        expectation(
            for: NSPredicate(format: "value != %@", original ?? ""),
            evaluatedWith: billboard
        )
        waitForExpectations(timeout: 5)
    }

    func testProductionRootCompactOpensRealDetailAndPersistsLibraryAction() {
        let app = launchProduction(.compact)

        let card = hittableHomeElement("mobile_title_movie_550", in: app)
        XCTAssertNotNil(card)
        guard let card else { return }
        card.tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))
        assertLoadedDetailPoster(in: app, expectedWidth: 96, expectedGap: 20)

        let watchlist = app.buttons["mobile_detail_watchlist"]
        reveal(watchlist, in: app)
        XCTAssertEqual(watchlist.label, "Remove from Watchlist")
        watchlist.tap()
        expectation(
            for: NSPredicate(format: "label == %@", "Add to Watchlist"),
            evaluatedWith: app.buttons["mobile_detail_watchlist"]
        )
        waitForExpectations(timeout: 5)

        XCTAssertFalse(app.buttons["Back"].exists)
        swipeBack(in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_home"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_detail"].exists)
    }

    func testProductionDetailMetadataActionsExistInCompactAndRegularLayouts() {
        let cases = [
            MetadataLayoutCase(layout: .compact, language: nil, accessibilityText: false, typeLabel: "Movie"),
            MetadataLayoutCase(layout: .regular, language: nil, accessibilityText: false, typeLabel: "Movie"),
            MetadataLayoutCase(layout: .compact, language: "es", accessibilityText: true,
                               typeLabel: "Película"),
        ]
        for testCase in cases {
            let app = launchProduction(
                testCase.layout, language: testCase.language,
                accessibilityTextSize: testCase.accessibilityText
            )
            openProductionDetail(in: app)

            let year = app.buttons["mobile_detail_year"]
            let type = app.buttons["mobile_detail_type"]
            let drama = app.buttons["mobile_detail_genre_18"]
            let thriller = app.buttons["mobile_detail_genre_53"]
            for action in [year, type, drama, thriller] {
                XCTAssertTrue(action.waitForExistence(timeout: 5),
                              "\(testCase.layout) must expose \(action.identifier)")
                XCTAssertTrue(action.isEnabled, "\(action.identifier) must remain actionable")
            }
            XCTAssertEqual(year.label, "1999")
            XCTAssertEqual(type.label, testCase.typeLabel)
            XCTAssertEqual(drama.label, "Drama")
            XCTAssertEqual(thriller.label, "Thriller")
            let studios = identifiedElement("mobile_detail_metadata_studios-networks", in: app)
            reveal(studios, in: app)
            XCTAssertTrue(studios.exists,
                          "\(testCase.layout) must retain rich metadata at the requested locale/text size")
            app.terminate()
        }
    }

    func testProductionDetailMetadataAccessibilityActionsOpenExactSearchScopes() {
        assertProductionDetailRoute(actionID: "mobile_detail_year", selectedFacet: "1990s")
        assertProductionDetailRoute(actionID: "mobile_detail_type", selectedFacet: nil)
        assertProductionDetailRoute(actionID: "mobile_detail_genre_18", selectedFacet: "Drama")
        assertProductionDetailRoute(actionID: "mobile_detail_genre_53", selectedFacet: "Thriller")
    }

    func testProductionDetailRichMetadataAndRegionalProviderRoute() {
        let cases: [(ProductionLayout, String?, Bool)] = [
            (.compact, nil, false), (.regular, nil, false),
            (.compact, "es", true), (.compact, "sv", true),
        ]
        for (layout, language, accessibilityTextSize) in cases {
            let app = launchProduction(
                layout, language: language, accessibilityTextSize: accessibilityTextSize
            )
            openProductionDetail(in: app)
            let provider = app.buttons["mobile_detail_provider_8"]
            reveal(provider, in: app)
            XCTAssertEqual(provider.label, "FixtureFlix")
            // TMDB's terms require the JustWatch credit wherever a title's availability shows.
            let detailCredit = [
                "es": "Disponibilidad de transmisión proporcionada por JustWatch a través de TMDB.",
                "sv": "Streamingtillgänglighet tillhandahålls av JustWatch till TMDB.",
            ][language ?? ""] ?? "Streaming availability supplied by JustWatch through TMDB."
            XCTAssertTrue(app.staticTexts[detailCredit].exists,
                          "\(layout.rawValue)/\(language ?? "en") detail must credit JustWatch")
            for identifier in ["studios-networks", "countries", "languages", "budget", "revenue"] {
                XCTAssertGreaterThan(identifiedCount("mobile_detail_metadata_\(identifier)", in: app), 0,
                              "\(layout.rawValue)/\(language ?? "en") must expose \(identifier)")
            }
            XCTAssertTrue(app.buttons["mobile_detail_creator_99"].exists)

            provider.tap()
            XCTAssertTrue(app.descendants(matching: .any)["mobile_service_channel"].waitForExistence(timeout: 5),
                          "the title provider must open its exact region-qualified service destination")
            let serviceCredit = [
                "es": "Disponibilidad de transmisión por JustWatch",
                "sv": "Streamingtillgänglighet från JustWatch",
            ][language ?? ""] ?? "Streaming availability by JustWatch"
            XCTAssertTrue(
                app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", serviceCredit))
                    .firstMatch.waitForExistence(timeout: 5),
                "\(layout.rawValue)/\(language ?? "en") service channel must credit JustWatch"
            )
            app.terminate()
        }
    }

    func testProductionDetailProviderFailureKeepsFactsAndRetriesOnlyAvailability() {
        let app = launchProduction(.compact, discoveryFault: "detail-providers")
        openProductionDetail(in: app)

        let recovery = identifiedElement("mobile_detail_provider_recovery", in: app, type: .staticText)
        reveal(recovery, in: app)
        XCTAssertGreaterThan(identifiedCount("mobile_detail_metadata_budget", in: app), 0,
                      "partial provider failure must retain usable production facts")
        let retry = app.buttons["Retry"]
        XCTAssertTrue(retry.exists)
        retry.tap()

        let provider = app.buttons["mobile_detail_provider_8"]
        XCTAssertTrue(provider.waitForExistence(timeout: 5))
        XCTAssertEqual(provider.label, "FixtureFlix")
        XCTAssertEqual(identifiedCount("mobile_detail_provider_recovery", in: app), 0)
    }

    func testProductionDetailAuthoritativeEmptyProvidersDoNotInventFailureOrHeading() {
        let app = launchProduction(.compact, discoveryFault: "detail-providers-empty")
        openProductionDetail(in: app)

        let budget = identifiedElement("mobile_detail_metadata_budget", in: app, type: .staticText)
        reveal(budget, in: app)
        XCTAssertTrue(budget.exists, "authoritative provider-empty must retain independent production facts")
        XCTAssertEqual(identifiedCount("mobile_detail_provider_recovery", in: app), 0)
        XCTAssertEqual(identifiedCount("mobile_detail_metadata_providers", in: app), 0)
    }

    func testProductionDetailFullySparseMetadataOmitsEveryEmptyHeading() {
        let app = launchProduction(.compact, discoveryFault: "detail-metadata-empty")
        openProductionDetail(in: app)

        XCTAssertEqual(identifiedCount("mobile_detail_metadata_providers", in: app), 0)
        XCTAssertEqual(identifiedCount("mobile_detail_provider_recovery", in: app), 0)
        for identifier in ["studios-networks", "countries", "languages", "budget", "revenue"] {
            XCTAssertEqual(identifiedCount("mobile_detail_metadata_\(identifier)", in: app), 0)
        }
        XCTAssertFalse(app.buttons["mobile_detail_creator_99"].exists)
    }

    func testProductionDetailProviderFailureNoticeLocalizesInSpanishAndSwedish() {
        let cases = [
            ("es", "No se pudo verificar la disponibilidad de transmisión", "Reintentar"),
            ("sv", "Streamingtillgängligheten kunde inte verifieras", "Försök igen"),
        ]
        for (language, notice, retryLabel) in cases {
            let app = launchProduction(
                .compact, language: language, discoveryFault: "detail-providers",
                accessibilityTextSize: true
            )
            openProductionDetail(in: app)
            let recovery = identifiedElement("mobile_detail_provider_recovery", in: app, type: .staticText)
            reveal(recovery, in: app)
            XCTAssertTrue(app.staticTexts[notice].exists)
            XCTAssertTrue(app.buttons[retryLabel].isHittable)
            app.terminate()
        }
    }

    func testTitleCardRefusalPresentsAccessibleRetryAndRetryAppliesOriginalAction() {
        let app = launchProduction(.compact, titleMenuRefusal: true)
        guard let card = hittableHomeElement("mobile_title_movie_550", in: app) else {
            XCTFail("Expected the seeded title card")
            return
        }

        card.press(forDuration: 1)
        let remove = app.buttons["Remove from Watchlist"]
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        remove.tap()

        let alert = app.alerts["Couldn’t save change"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts[
            "Couldn’t update Watchlist. Your current state is still shown."
        ].exists)
        // The system alert exposes each action as a wrapper button around the real one, both labelled Retry.
        let retry = alert.buttons["Retry"].firstMatch
        XCTAssertTrue(retry.exists)
        retry.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))

        // The title may leave its only visible rail. If another Home source still retains it, its next menu must
        // expose the committed desired state rather than replaying the original toggle in the opposite direction.
        if card.waitForExistence(timeout: 2) {
            card.press(forDuration: 1)
            XCTAssertTrue(app.buttons["Add to Watchlist"].waitForExistence(timeout: 3))
        }
    }

    func testProductionDetailSupportsNativeEdgeSwipeBack() {
        let app = launchProduction(.compact)
        let card = hittableHomeElement("mobile_title_movie_550", in: app)
        XCTAssertNotNil(card)
        guard let card else { return }
        // `XCUIElement.tap()` first scrolls a partially visible SwiftUI NavigationLink to its preferred
        // accessibility activation point. That changes the app before the tap and cannot represent a physical
        // tap on the already visible poster. Tap the visible intersection directly so this test measures Den's
        // navigation restoration rather than XCUI's synthetic pre-navigation scroll.
        tapVisibleContent(card, in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Back"].exists)

        swipeBack(in: app)

        XCTAssertTrue(app.descendants(matching: .any)["mobile_home"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_detail"].exists)
    }

    func testSearchDetailSupportsNativeEdgeSwipeBack() {
        let app = launchProduction(.compact)
        selectProductionTab("search", label: "Search", in: app)
        let field = app.textFields["Search movies and series"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        // The production fixture performs one launch-time library refresh. Let that content-context publication
        // settle before entering the query so this test measures navigation rather than fixture initialization.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        for _ in 0..<3 where field.value as? String != "Production" {
            field.tap()
            field.typeText("Production")
            RunLoop.current.run(until: Date().addingTimeInterval(0.75))
        }
        XCTAssertEqual(field.value as? String, "Production")

        guard let card = hittableElement("mobile_title_movie_550", in: app, timeout: 10) else {
            XCTFail("Expected the local Search result")
            return
        }
        card.tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))

        swipeBack(in: app)

        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_detail"].exists)
        XCTAssertEqual(field.value as? String, "Production")
    }

    func testSwipeBackRestoresVerticalAndHorizontalHomePositions() {
        let app = launchProduction(.compact)
        let home = app.scrollViews["mobile_home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))

        let heading = home.staticTexts["Watchlist"]
        reveal(heading, in: app, scrolling: home)
        let watchlistRail = app.scrollViews["mobile_rail_Watchlist"]
        reveal(watchlistRail, in: app, scrolling: home)
        var revealed: XCUIElement?
        for _ in 0..<3 where revealed == nil {
            watchlistRail.swipeLeft()
            revealed = hittableElement("mobile_title_movie_551", in: app, timeout: 1.5)
        }
        guard let card = revealed else {
            XCTFail("Expected a horizontally revealed Watchlist card")
            return
        }
        XCTAssertTrue(heading.exists)
        let originalVertical = heading.frame.minY
        let originalHorizontal = card.frame.minX

        // `XCUIElement.tap()` first scrolls a partially visible SwiftUI NavigationLink to its preferred
        // accessibility activation point. That changes the app before the tap and cannot represent a physical
        // tap on the already visible poster. Tap the visible intersection directly so this test measures Den's
        // navigation restoration rather than XCUI's synthetic pre-navigation scroll.
        tapVisibleContent(card, in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))
        swipeBack(in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 5))

        guard let restoredCard = hittableElement("mobile_title_movie_551", in: app) else {
            XCTFail("Expected the same Watchlist card after navigating back")
            return
        }
        XCTAssertEqual(heading.frame.minY, originalVertical, accuracy: 2)
        XCTAssertEqual(restoredCard.frame.minX, originalHorizontal, accuracy: 2)
    }

    func testSelectedHomeTabPopsAHomeDestinationToRoot() {
        let app = launchProduction(.compact)
        let card = app.buttons["mobile_title_movie_554"]
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))

        selectProductionTab("home", label: "Home", in: app)

        XCTAssertTrue(app.descendants(matching: .any)["mobile_home"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["mobile_detail"].exists)
    }

    private func swipeBack(in app: XCUIApplication) {
        let window = app.windows.firstMatch
        let detail = app.descendants(matching: .any)["mobile_detail"]
        for _ in 0..<3 {
            // iOS 27's screen-edge recogniser does not begin for a touch held down 0.1 s four points in: start on
            // the edge itself and move at once, fast, as a physical edge swipe does.
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.0, dy: 0.5))
                .press(
                    forDuration: 0.02,
                    thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)),
                    withVelocity: .fast, thenHoldForDuration: 0
                )
            if detail.waitForNonExistence(timeout: 1.5) { return }
        }
        XCTFail("The native edge-swipe did not dismiss detail after three deliberate gestures")
    }

    /// Tap the actually exposed portion of a scroll card. Its accessibility frame can extend underneath Den's
    /// floating bottom navigation; clipping only to the window made these tests tap the Home/Watchlist tab at
    /// y≈96% instead of the poster whenever a card sat at the viewport edge.
    private func tapVisibleContent(_ element: XCUIElement, in app: XCUIApplication) {
        let window = app.windows.firstMatch
        let viewport = contentViewport(in: app, inset: 2)
        let visible = element.frame.intersection(viewport)
        XCTAssertFalse(visible.isNull)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return }
        window.coordinate(withNormalizedOffset: CGVector(
            dx: visible.midX / window.frame.width,
            dy: visible.midY / window.frame.height
        )).tap()
    }

    private func contentViewport(in app: XCUIApplication, inset: CGFloat = 1) -> CGRect {
        var viewport = app.windows.firstMatch.frame.insetBy(dx: inset, dy: inset)
        // Production's tab bar, or the smoke fixture's mirror of it: either floats over the bottom of the content.
        var navigation = app.descendants(matching: .any)["mobile_tab_home"]
        if !navigation.exists { navigation = app.descendants(matching: .any)["smoke_tab_home"] }
        if navigation.exists, navigation.frame.minY > viewport.minY {
            viewport.size.height = max(0, navigation.frame.minY - viewport.minY - inset)
        }
        return viewport
    }

    /// A title can legitimately appear in multiple home rows. XCUI's identifier subscript picks an arbitrary
    /// duplicate, including a card outside a horizontal rail's viewport, so navigation tests must tap the visible
    /// instance rather than depending on accessibility-tree ordering.
    private func hittableElement(_ identifier: String, in app: XCUIApplication,
                                 timeout: TimeInterval = 5) -> XCUIElement? {
        let query = app.descendants(matching: .any).matching(identifier: identifier)
        let viewport = contentViewport(in: app)
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            // `isHittable` itself records an XCTest failure when SwiftUI briefly publishes a duplicate whose
            // activation point is invalid. Frame intersection identifies the on-screen duplicate without asking
            // XCUI to synthesize a hit point for every off-screen rail item first.
            if let element = query.allElementsBoundByIndex.first(where: {
                !$0.frame.isEmpty && !$0.frame.isNull && viewport.intersects($0.frame)
            }) { return element }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        return nil
    }

    /// Home virtualizes rows below the fold, and a title can also have off-screen duplicates in horizontal rails.
    /// Walk the vertical container while selecting only an instance whose frame is actually in the window.
    private func hittableHomeElement(_ identifier: String, in app: XCUIApplication) -> XCUIElement? {
        let query = app.descendants(matching: .any).matching(identifier: identifier)
        let home = app.scrollViews["mobile_home"]
        let viewport = contentViewport(in: app)
        guard home.waitForExistence(timeout: 10) else { return nil }
        for _ in 0..<8 {
            let candidates = query.allElementsBoundByIndex.filter {
                !$0.frame.isEmpty && !$0.frame.isNull
                    && $0.frame.maxX > viewport.minX && $0.frame.minX < viewport.maxX
            }
            if let element = candidates.first(where: {
                !$0.frame.isEmpty && !$0.frame.isNull && viewport.intersects($0.frame)
            }) { return element }
            guard let nearest = candidates.min(by: {
                abs($0.frame.midY - viewport.midY) < abs($1.frame.midY - viewport.midY)
            }) else {
                // Explicit card retirement intentionally removes far card accessibility/navigation graphs.
                // Advance the vertical viewport so the row can admit its near-window cells before querying again.
                home.swipeUp()
                continue
            }
            if nearest.frame.minY >= viewport.maxY {
                home.swipeUp()
            } else if nearest.frame.maxY <= viewport.minY {
                home.swipeDown()
            } else {
                return nil
            }
        }
        return nil
    }

    private func assertSearchFieldClearsNavigation(in app: XCUIApplication) {
        let field = app.textFields["Search movies and series"]
        let navigation = app.descendants(matching: .any)["mobile_tab_search"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(field.isHittable)
        XCTAssertTrue(navigation.exists)
        XCTAssertLessThan(field.frame.maxY, navigation.frame.minY)
    }

    func testProductionRootRegularUsesSharedBottomNavigation() throws {
        let app = launchProduction(.regular)
        assertProductionHome(in: app)
        guard app.windows.firstMatch.frame.width >= 700 else {
            throw XCTSkip("The regular layout requires the iPad UI-test lane.")
        }
        XCTAssertFalse(app.descendants(matching: .any)["mobile_sidebar_settings"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_tab_settings"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_tab_search"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["mobile_tab_library"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_tab_watchlist"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["mobile_home_search"].exists)

        selectProductionTab("search", label: "Search", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        assertSearchFieldClearsNavigation(in: app)
        XCTAssertTrue(app.buttons["Search category, Titles"].exists)
        XCTAssertTrue(app.buttons["mobile_search_scope_tab_all"].exists)
        XCTAssertTrue(app.buttons["Filters"].exists)
        selectProductionTab("home", label: "Home", in: app)
        assertProductionHome(in: app)

        let card = app.descendants(matching: .any)["mobile_title_movie_550"]
        XCTAssertTrue(card.exists)
        card.tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))
        assertLoadedDetailPoster(in: app, expectedWidth: 180, expectedGap: 40)
        XCTAssertFalse(app.buttons["Back"].exists)
        swipeBack(in: app)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_home"].waitForExistence(timeout: 5))

        selectProductionTab("settings", label: "Settings", in: app)
        assertProductionSettings(in: app)
    }

    func testFirstRunOffersRecoveryWithoutPretendingToPair() {
        let app = XCUIApplication()
        app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
        app.launchArguments += ["--uitesting", "--mobile-recovery-smoke", "-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        // The first-run screen focuses its code field on appearance, which raises the keyboard and re-lays out the
        // scroll view. Let that settle before tapping the link so the tap cannot land on a moving target.
        let codeField = app.textFields["Link code"]
        XCTAssertTrue(codeField.waitForExistence(timeout: 10))
        let focused = NSPredicate(format: "hasKeyboardFocus == true")
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: focused, object: codeField)], timeout: 10),
            .completed, "the code field never took keyboard focus"
        )
        let recovery = app.buttons["Open with a recovery code"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 10))
        recovery.tap()
        XCTAssertTrue(app.navigationBars["Recovery Code"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["mobile_recovery_redeem_code"].exists)
        XCTAssertTrue(app.buttons["mobile_recovery_redeem"].exists)
        XCTAssertFalse(app.staticTexts["Linked through"].exists)
    }

    /// A build with no Den server asks for one before linking: the address is checked, a failure says why and keeps a
    /// retry, and the local library stays one tap away. A test run reaches no server, so every check fails.
    func testFirstRunWithoutServerAsksForServer() {
        let app = XCUIApplication()
        app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
        app.launchArguments += ["--uitesting", "--mobile-recovery-smoke", "--no-server",
                                "-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        let address = app.textFields["pairing_server_address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10), "the no-server launch opens on the connect step")
        XCTAssertTrue(address.isHittable)
        XCTAssertFalse(app.textFields["Link code"].exists, "linking waits for a server")
        let connect = app.buttons["pairing_server_connect"]
        XCTAssertTrue(connect.exists)
        XCTAssertFalse(connect.isEnabled, "nothing to check before an address is typed")
        XCTAssertTrue(app.buttons["pairing_use_locally"].isHittable, "the local library is offered beside it")

        address.tap()
        address.typeText("den.example.com")
        XCTAssertTrue(connect.isEnabled)
        connect.tap()
        let failure = app.descendants(matching: .any)["pairing_server_error"]
        XCTAssertTrue(failure.waitForExistence(timeout: 15), "an unreachable server is named")
        XCTAssertTrue(failure.label.contains("couldn’t reach"), failure.label)
        XCTAssertTrue(connect.isEnabled, "the failure keeps a way to try again")
        XCTAssertEqual(connect.label, "Try again")

        connect.tap()
        XCTAssertTrue(failure.waitForExistence(timeout: 15), "a retry that fails again says so again")
        app.buttons["pairing_use_locally"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: address)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed,
                       "going on without a server leaves the connect step")
    }

    private static let recoveryExpectations = [
            RecoveryExpectation(
                mode: "authorityLost", language: "en", title: "Profile changed",
                message: "Playback stopped before another profile could use this source.",
                done: "Done", primary: nil
            ),
            RecoveryExpectation(
                mode: "superseded", language: "en", title: "Playback changed",
                message: "A newer viewing was saved. Den left it unchanged and stopped this player.",
                done: "Done", primary: nil
            ),
            RecoveryExpectation(
                mode: "finalReceiptFailure", language: "en", title: "Progress not saved",
                message: "Your progress couldn’t be saved. Try again before continuing.", done: "Done", primary: "Try Again"
            ),
            RecoveryExpectation(
                mode: "nextEpisodeFailure", language: "en", title: "Next episode unavailable",
                message: "Den couldn’t verify whether another episode follows. Try again.", done: "Done", primary: "Try Again"
            ),
            RecoveryExpectation(
                mode: "caughtUp", language: "en", title: "Episode finished", message: "You’re all caught up.", done: "Done", primary: nil
            ),
            RecoveryExpectation(
                mode: "continueEpisode", language: "en", title: "Episode finished",
                message: "Continue when you’re ready.", done: "Done", primary: "Play Next Episode"
            ),
            RecoveryExpectation(
                mode: "authorityLost", language: "es", title: "El perfil cambió",
                message: "La reproducción se detuvo antes de que otro perfil pudiera usar esta fuente.",
                done: "Listo", primary: nil
            ),
            RecoveryExpectation(
                mode: "superseded", language: "es", title: "La reproducción cambió",
                message: "Se guardó una reproducción más reciente. Den la dejó sin cambios y detuvo este reproductor.",
                done: "Listo", primary: nil
            ),
            RecoveryExpectation(
                mode: "finalReceiptFailure", language: "es", title: "El progreso no se guardó",
                message: "No se pudo guardar tu progreso. Inténtalo de nuevo antes de continuar.",
                done: "Listo", primary: "Inténtalo de nuevo"
            ),
            RecoveryExpectation(
                mode: "nextEpisodeFailure", language: "es",
                title: "El siguiente episodio no está disponible",
                message: "Den no pudo comprobar si hay otro episodio. Inténtalo de nuevo.",
                done: "Listo", primary: "Inténtalo de nuevo"
            ),
            RecoveryExpectation(
                mode: "caughtUp", language: "es", title: "Episodio terminado", message: "Estás al día.", done: "Listo", primary: nil
            ),
            RecoveryExpectation(
                mode: "continueEpisode", language: "es", title: "Episodio terminado",
                message: "Continúa cuando quieras.", done: "Listo", primary: "Reproducir el siguiente episodio"
            ),
            RecoveryExpectation(
                mode: "authorityLost", language: "sv", title: "Profilen ändrades",
                message: "Uppspelningen stoppades innan en annan profil kunde använda den här källan.",
                done: "Klart", primary: nil
            ),
            RecoveryExpectation(
                mode: "superseded", language: "sv", title: "Uppspelningen ändrades",
                message: "En nyare visning sparades. Den lämnade den oförändrad och stoppade den här spelaren.",
                done: "Klart", primary: nil
            ),
            RecoveryExpectation(
                mode: "finalReceiptFailure", language: "sv", title: "Förloppet sparades inte",
                message: "Ditt förlopp kunde inte sparas. Försök igen innan du fortsätter.",
                done: "Klart", primary: "Försök igen"
            ),
            RecoveryExpectation(
                mode: "nextEpisodeFailure", language: "sv",
                title: "Nästa avsnitt är inte tillgängligt",
                message: "Den kunde inte kontrollera om det finns ett avsnitt till. Försök igen.",
                done: "Klart", primary: "Försök igen"
            ),
            RecoveryExpectation(
                mode: "caughtUp", language: "sv", title: "Avsnittet är slut", message: "Du har sett allt.", done: "Klart", primary: nil
            ),
            RecoveryExpectation(
                mode: "continueEpisode", language: "sv", title: "Avsnittet är slut",
                message: "Fortsätt när du är redo.", done: "Klart", primary: "Spela nästa avsnitt"
            ),
    ]

    func testPlaybackRecoveryOverlayLocalizesNoticesActionsAndReplacement() {
        for expectation in Self.recoveryExpectations {
            let app = launchPlaybackRecovery(expectation.mode, language: expectation.language)
            let identifiedTitle = app.staticTexts["mobile_recovery_title"]
            let identifiedMessage = app.staticTexts["mobile_recovery_message"]
            let title = identifiedTitle.exists ? identifiedTitle : app.staticTexts[expectation.title]
            let message = identifiedMessage.exists ? identifiedMessage : app.staticTexts[expectation.message]
            let done = app.buttons["mobile_recovery_done"]
            XCTAssertTrue(title.waitForExistence(timeout: 5), "\(expectation.language) \(expectation.mode)")
            XCTAssertTrue(message.exists, "\(expectation.language) \(expectation.mode)")
            XCTAssertEqual(title.label, expectation.title)
            XCTAssertEqual(message.label, expectation.message)
            XCTAssertEqual(done.label, expectation.done)
            XCTAssertTrue(done.isHittable)
            XCTAssertLessThan(title.frame.minY, message.frame.minY)
            XCTAssertLessThan(message.frame.minY, done.frame.minY)
            if let primary = expectation.primary {
                let action = app.buttons[expectation.mode.contains("Failure")
                    ? "mobile_recovery_retry" : "mobile_recovery_continue"]
                XCTAssertEqual(action.label, primary)
                XCTAssertTrue(action.isHittable)
            }

            if expectation.mode == "finalReceiptFailure", expectation.language == "es" {
                app.buttons["mobile_recovery_retry"].tap()
                XCTAssertNotEqual(app.staticTexts["mobile_recovery_title"].label, expectation.title,
                                  "the older localized recovery must not cover its replacement")
                XCTAssertEqual(app.staticTexts["mobile_recovery_title"].label, "Episodio terminado")
                XCTAssertEqual(app.staticTexts["mobile_recovery_message"].label, "Continúa cuando quieras.")
                XCTAssertEqual(app.buttons["mobile_recovery_continue"].label,
                               "Reproducir el siguiente episodio")
            }
            app.terminate()
        }
    }

    func testLocalOnlyLibraryActionAndPlaybackVisibility() {
        let app = launch(.local)
        let authority = app.staticTexts["smoke_authority_value"]
        XCTAssertTrue(authority.waitForExistence(timeout: 5))
        XCTAssertTrue(authority.label.contains("Local only"))
        XCTAssertFalse(app.buttons["smoke_play"].exists)

        let action = app.buttons["smoke_watchlist_action"]
        XCTAssertEqual(action.label, "Add to Watchlist")
        action.tap()
        XCTAssertEqual(action.label, "Remove from Watchlist")

        selectTab("settings", in: app)
        XCTAssertTrue(app.staticTexts["settings_playback_targets"].label.contains("None"))
        reveal(app.buttons["smoke_terms_link"], in: app).tap()
        XCTAssertTrue(app.navigationBars["Terms of Use"].waitForExistence(timeout: 5))
    }

    func testEpisodeTapPlaysExactlyAndDestructiveSeriesActions() {
        let app = launch(.owner)
        let episodeTwo = app.buttons["smoke_play_episode_2"]
        reveal(episodeTwo, in: app).tap()
        XCTAssertTrue(app.staticTexts["smoke_selected_episode"].label.contains("Season 1, Episode 2"))
        XCTAssertEqual(
            app.staticTexts["smoke_episode_playback_status"].label,
            "Playing Season 1, Episode 2"
        )

        reveal(app.buttons["smoke_mark_episode_seen"], in: app).tap()
        XCTAssertEqual(app.staticTexts["smoke_episode_status"].label, "1 of 3 seen")
        reveal(app.buttons["smoke_mark_series_seen"], in: app).tap()
        XCTAssertEqual(app.staticTexts["smoke_episode_status"].label, "3 of 3 seen")

        reveal(app.buttons["smoke_unwatch_all"], in: app).tap()
        let destructive = app.alerts.buttons["Unwatch All Episodes"]
        XCTAssertTrue(destructive.waitForExistence(timeout: 5))
        destructive.tap()
        XCTAssertEqual(app.staticTexts["smoke_episode_status"].label, "0 of 3 seen")
        // The selected-episode row scrolled out of the lazily mounted list while the controls below it were used.
        let selected = app.staticTexts["smoke_selected_episode"]
        for _ in 0..<6 where !selected.exists { app.swipeDown() }
        XCTAssertTrue(selected.label.contains("Season 1, Episode 2"))
    }

    func testOwnerExactTargetTransportAndSettingsReceipt() {
        let app = launch(.owner)
        let target = app.staticTexts["smoke_playback_target"]
        reveal(target, in: app)
        XCTAssertTrue(target.label.contains("Living Room TV"))

        reveal(app.buttons["smoke_play"], in: app).tap()
        XCTAssertEqual(app.staticTexts["smoke_playback_status"].label, "Playing")
        reveal(app.buttons["smoke_pause"], in: app).tap()
        XCTAssertEqual(app.staticTexts["smoke_playback_status"].label, "Paused")
        reveal(app.buttons["smoke_skip_back_15"], in: app).tap()
        XCTAssertEqual(app.staticTexts["smoke_playback_status"].label, "Skipped back 15 seconds")
        reveal(app.buttons["smoke_skip_ahead_30"], in: app).tap()
        XCTAssertEqual(app.staticTexts["smoke_playback_status"].label, "Skipped ahead 30 seconds")
        reveal(app.buttons["smoke_switch_target"], in: app).tap()
        XCTAssertTrue(target.label.contains("Bedroom TV"))
        XCTAssertEqual(app.staticTexts["smoke_playback_status"].label, "Playing")

        selectTab("settings", in: app)
        XCTAssertTrue(app.buttons["smoke_manage_devices"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["settings_playback_targets"].label.contains("2 available"))
        // The receipt row sits below the fold of the Settings list, which mounts its rows lazily.
        XCTAssertTrue(reveal(app.staticTexts["settings_last_play_target"], in: app).label.contains("Bedroom TV"))
    }

    func testOwnerCredentialHandoffsAreReachableAndRetireOnKidReplacement() {
        let app = launch(.owner)
        selectTab("settings", in: app)

        let metadata = reveal(app.descendants(matching: .any)["mobile_metadata_credentials_handoff"], in: app)
        XCTAssertTrue(metadata.isHittable)
        XCTAssertEqual(metadata.label, "Manage metadata providers on the web")
        XCTAssertTrue(app.staticTexts[
            "Household metadata providers are managed in Den Web and already supply this phone through its linked household."
        ].exists)

        let appleTVAccess = reveal(app.descendants(matching: .any)["mobile_apple_tv_access_handoff"], in: app)
        XCTAssertTrue(appleTVAccess.isHittable)
        XCTAssertEqual(appleTVAccess.label, "Manage Apple TV away-from-home access on the web")
        XCTAssertTrue(app.staticTexts[
            "This manages Apple TV away-from-home access. It does not change this installed phone’s access token."
        ].exists)

        reveal(app.buttons["smoke_use_kid"], in: app).tap()
        XCTAssertTrue(metadata.waitForNonExistence(timeout: 2))
        XCTAssertTrue(appleTVAccess.waitForNonExistence(timeout: 2))
    }

    func testAuthoritySwitchClearsRetainedUIAndFailClosesControls() {
        let app = launch(.owner)
        selectTab("search", in: app)
        let field = app.textFields["smoke_search_field"]
        field.tap()
        field.typeText("fixture")
        app.buttons["smoke_search_action"].tap()
        XCTAssertTrue(app.staticTexts["smoke_search_result"].exists)
        if app.keyboards.firstMatch.exists { app.keyboards.buttons["Return"].tap() }

        selectTab("home", in: app)
        app.buttons["smoke_open_detail"].tap()
        XCTAssertTrue(app.staticTexts["smoke_detail_title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["smoke_detail_play_on_tv"].exists)
        app.buttons["smoke_detail_use_kid"].tap()

        XCTAssertTrue(app.buttons["smoke_open_detail"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["smoke_play"].exists, "transition must not retain the Owner capability")
        selectTab("search", in: app)
        XCTAssertEqual(app.textFields["smoke_search_field"].value as? String, "Search Den")
        XCTAssertFalse(app.staticTexts["smoke_search_result"].exists)
        selectTab("settings", in: app)
        XCTAssertFalse(app.buttons["smoke_manage_devices"].exists)
        XCTAssertTrue(app.staticTexts["settings_playback_targets"].label.contains("None"))
    }

    func testFreshKidCanControlPlaybackWithoutDeviceAdministration() {
        let app = launch(.kid)
        XCTAssertTrue(app.staticTexts["smoke_authority_value"].label.contains("Kids"))
        // Resolve the fixed navigation before scrolling the lazy Home list. One full-suite run wedged inside
        // XCUI's next accessibility snapshot after the swipe (the five-second wait never reached its first
        // predicate check and the case was SIGTERMed at 150 seconds). The tab cannot move while the list scrolls,
        // so retain its already-proven location and avoid asking the snapshot service for the same fixed bar again.
        let window = app.windows.firstMatch
        let windowFrame = window.frame
        let settingsTab = app.buttons["smoke_tab_settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 5))
        let settingsTabFrame = settingsTab.frame
        XCTAssertFalse(settingsTabFrame.isEmpty)
        let settingsTabPosition = CGVector(
            dx: settingsTabFrame.midX / windowFrame.width,
            dy: settingsTabFrame.midY / windowFrame.height
        )
        reveal(app.buttons["smoke_play"], in: app)
        XCTAssertTrue(app.buttons["smoke_play"].exists)
        XCTAssertTrue(app.staticTexts["smoke_playback_target"].label.contains("Living Room TV"))
        window.coordinate(withNormalizedOffset: settingsTabPosition).tap()
        XCTAssertFalse(app.buttons["smoke_manage_devices"].exists)
        XCTAssertTrue(app.staticTexts["settings_playback_targets"].label.contains("2 available"))
    }

    func testNativePlaybackSourceResumeAndTrackPresentation() {
        let app = launch(.playback)
        let resume = app.staticTexts["smoke_native_resume"]
        reveal(resume, in: app)
        XCTAssertTrue(resume.label.contains("18:42"))

        reveal(app.buttons["smoke_native_choose_source"], in: app).tap()
        XCTAssertTrue(app.descendants(matching: .any)["Choose Source"].waitForExistence(timeout: 5))
        app.buttons["smoke_native_source_1080p"].tap()
        let source = app.staticTexts["smoke_native_source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertTrue(source.label.contains("1080p · Direct"))

        // "Open Player" is the list's last row, so it stays partly under the bottom bar at the end of the scroll.
        tapVisibleContent(
            reveal(app.buttons["smoke_native_open_player"], in: app, visiblePortionSuffices: true), in: app
        )
        XCTAssertTrue(app.descendants(matching: .any)["Fixture Player"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["smoke_native_player_status"].label.contains("Ready at 18:42"))
        XCTAssertTrue(app.staticTexts["smoke_native_audio"].label.contains("English"))
        XCTAssertTrue(app.staticTexts["smoke_native_subtitles"].label.contains("Automatic"))
        reveal(app.buttons["smoke_native_play_pause"], in: app).tap()
        XCTAssertTrue(app.staticTexts["smoke_native_player_status"].label.contains("Playing"))
        reveal(app.buttons["smoke_native_toggle_subtitles"], in: app).tap()
        XCTAssertTrue(app.staticTexts["smoke_native_subtitles"].label.contains("Off"))
        app.buttons["smoke_native_done"].tap()
        XCTAssertTrue(app.buttons["smoke_native_open_player"].waitForExistence(timeout: 5))
    }

    @discardableResult
    private func identifiedElement(
        _ identifier: String,
        in app: XCUIApplication,
        type: XCUIElement.ElementType = .any
    ) -> XCUIElement {
        app.descendants(matching: type).matching(identifier: identifier).element(boundBy: 0)
    }

    private func identifiedCount(_ identifier: String, in app: XCUIApplication) -> Int {
        app.descendants(matching: .any).matching(identifier: identifier).count
    }

    @discardableResult
    private func reveal(
        _ element: XCUIElement,
        in app: XCUIApplication,
        scrolling scrollTarget: XCUIElement? = nil,
        visiblePortionSuffices: Bool = false
    ) -> XCUIElement {
        let viewport = contentViewport(in: app)
        // XCUI taps an element's centre. An element merely overlapping the viewport can have its centre under the
        // floating bottom navigation, where the tap would select a tab instead of the control, so reveal until
        // the centre itself is in the content viewport. A control the scroll cannot lift clear of the bar (the last
        // row of a short list) is accepted by its exposed height, for the caller to tap with `tapVisibleContent`.
        func centreIsVisible() -> Bool {
            guard element.exists, !element.frame.isEmpty else { return false }
            if visiblePortionSuffices { return element.frame.intersection(viewport).height >= 12 }
            return viewport.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
        }
        for attempt in 0..<8 {
            if centreIsVisible() { return element }
            if element.exists, !element.frame.isEmpty {
                if element.frame.midY < viewport.minY {
                    (scrollTarget ?? app).swipeDown()
                } else {
                    (scrollTarget ?? app).swipeUp()
                }
            } else if attempt < 3 {
                (scrollTarget ?? app).swipeUp()
            } else {
                // A lazily mounted row that is not in the tree has scrolled out on either side; having looked
                // below, look above.
                (scrollTarget ?? app).swipeDown()
            }
        }
        XCTAssertTrue(element.waitForExistence(timeout: 2))
        XCTAssertFalse(element.frame.isEmpty)
        XCTAssertTrue(centreIsVisible(), "centre of \(element.frame) is outside the content viewport \(viewport)")
        return element
    }

    /// Brings a rail card and the retry control that follows its row into the content viewport together. Home mounts
    /// a rail's cards only near the viewport, so with the retry at the top of the screen the rail above it has none
    /// (the row was published, its cards are just not in the accessibility tree), and how far a swipe coasts varies
    /// from run to run. Short drags that stop dead move the content a known distance, so the rail's cards mount
    /// and settle before they are counted.
    private func revealCard(
        _ card: XCUIElement, withRetry retry: XCUIElement, in app: XCUIApplication
    ) {
        reveal(retry, in: app)
        let viewport = contentViewport(in: app)
        func centreIsVisible(_ element: XCUIElement) -> Bool {
            element.exists && !element.frame.isEmpty
                && viewport.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
        }
        let window = app.windows.firstMatch
        func nudge(contentDown: Bool) {
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: contentDown ? 0.35 : 0.65))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: contentDown ? 0.55 : 0.45))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        for _ in 0..<8 where !(centreIsVisible(card) && centreIsVisible(retry)) {
            // With the card in view but the retry pushed out below, content must move up; otherwise reveal
            // what is above.
            nudge(contentDown: !(centreIsVisible(card) && !centreIsVisible(retry)))
        }
        XCTAssertTrue(card.waitForExistence(timeout: 2), "the row's first card never mounted")
        XCTAssertTrue(centreIsVisible(card) && centreIsVisible(retry),
                      "card \(card.frame) and retry \(retry.frame) are not both in the content viewport \(viewport)")
    }

    private func selectTab(_ name: String, in app: XCUIApplication) {
        // The fixture mirrors production's explicit bottom navigation because iOS 27's private system TabView host
        // publishes no controls to XCUI on the supported simulator. Query its real labelled Button directly.
        let button = app.buttons["smoke_tab_\(name)"]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    private func launch(_ fixture: MobileFixture) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
        app.launchArguments += [
            "--uitesting", "--mobile-smoke-fixture", fixture.rawValue, "-ApplePersistenceIgnoreState", "YES",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        return app
    }

    private func launchProduction(
        _ layout: ProductionLayout,
        language: String? = nil,
        incomingURL: String? = nil,
        titleMenuRefusal: Bool = false,
        browseRetryDelay: Bool = false,
        policyReplacement: Bool = false,
        discoveryFault: String? = nil,
        initialSection: String? = nil,
        accessibilityTextSize: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
        app.launchArguments += [
            "--uitesting", "--mobile-production-smoke", layout.rawValue, "-ApplePersistenceIgnoreState", "YES",
        ]
        if let language { app.launchArguments += ["--mobile-smoke-language", language] }
        if let incomingURL { app.launchArguments += ["--mobile-open-url", incomingURL] }
        if titleMenuRefusal { app.launchArguments.append("--mobile-title-menu-refusal") }
        if browseRetryDelay {
            app.launchArguments.append("--mobile-browse-retry-delay")
            app.launchArguments += ["--mobile-browse-retry-policy", UUID().uuidString]
        }
        if policyReplacement { app.launchArguments.append("--mobile-policy-replacement") }
        if let discoveryFault {
            app.launchArguments += [
                "--mobile-discovery-fault", discoveryFault,
                "--mobile-discovery-run", UUID().uuidString.lowercased(),
            ]
        }
        if let initialSection { app.launchArguments += ["--mobile-start-section", initialSection] }
        if accessibilityTextSize {
            app.launchArguments += [
                "-UIPreferredContentSizeCategoryName",
                "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
            ]
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        return app
    }

    private func openProductionDetail(in app: XCUIApplication) {
        guard let card = hittableHomeElement("mobile_title_movie_550", in: app) else {
            XCTFail("Expected the seeded production title")
            return
        }
        card.tap()
        XCTAssertTrue(app.descendants(matching: .any)["mobile_detail"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mobile_detail_year"].waitForExistence(timeout: 5),
                      "the loaded detail exposes its first metadata action")
    }

    private func assertProductionHomeCuratedRetry(layout: ProductionLayout) {
        let app = launchProduction(layout, discoveryFault: "curated-page-two")
        let home = app.scrollViews["mobile_home"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        let retry = app.descendants(matching: .any)["mobile_home_curated_retry_trending"]
        let retained = home.descendants(matching: .any).matching(identifier: "mobile_title_movie_701")
        revealCard(retained.firstMatch, withRetry: retry, in: app)
        XCTAssertTrue(retry.label.contains("Couldn’t load this row"))
        XCTAssertTrue(retry.label.contains("discovery service didn’t answer"))
        XCTAssertTrue(retry.label.contains("Retry"))
        XCTAssertEqual(retained.count, 1, "the failed append must retain its first-page card")

        retry.tap()

        XCTAssertTrue(retry.waitForNonExistence(timeout: 5))
        XCTAssertTrue(retained.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(retained.count, 1, "the overlapping retry page must not duplicate retained cards")
        XCTAssertTrue(home.descendants(matching: .any)["mobile_title_movie_703"].waitForExistence(timeout: 5))
    }

    private func assertProductionDetailRoute(actionID: String, selectedFacet: String?) {
        let app = launchProduction(.compact)
        openProductionDetail(in: app)
        let action = app.buttons[actionID]
        XCTAssertTrue(action.waitForExistence(timeout: 5), "Expected accessible metadata action \(actionID)")
        action.tap()

        XCTAssertTrue(app.descendants(matching: .any)["mobile_search"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["mobile_search_scope_tab_movies"].isSelected,
                      "detail metadata routes must preserve the title's movie scope")
        if let selectedFacet {
            XCTAssertTrue(app.buttons["Remove \(selectedFacet) filter"].waitForExistence(timeout: 5),
                          "the route must apply the exact \(selectedFacet) facet")
        } else {
            let removeFacet = app.buttons.matching(
                NSPredicate(format: "label BEGINSWITH 'Remove ' AND label ENDSWITH ' filter'")
            )
            XCTAssertEqual(removeFacet.count, 0, "the media-type route must not invent a facet")
        }
        app.terminate()
    }

    private func launchPlaybackRecovery(_ mode: String, language: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
        app.launchArguments += [
            "--uitesting", "--mobile-playback-recovery", mode, language, "-ApplePersistenceIgnoreState", "YES",
        ]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        return app
    }

    private func assertProductionHome(in app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["mobile_home"].waitForExistence(timeout: 10))
        guard let card = hittableHomeElement("mobile_title_movie_550", in: app) else {
            XCTFail("the windowed Home feed should admit the fixture title while scrolling")
            return
        }
        XCTAssertTrue(card.label.contains("Production Fixture Movie 1, 1999"))
        XCTAssertTrue(card.label.contains("TMDB rated 8.2"))
        XCTAssertTrue(card.label.contains("On your watchlist"))
    }

    private func assertProductionSettings(in app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["mobile_settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["mobile_local_addons_link"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["mobile_terms_link"].exists)
    }

    private func assertLoadedDetailPoster(
        in app: XCUIApplication, expectedWidth: CGFloat, expectedGap: CGFloat
    ) {
        // The seeded library already supplies the year before Detail finishes loading. A genre action exists only
        // after the detail response, so use it as the load barrier and keep the year as the header geometry probe.
        XCTAssertTrue(app.buttons["mobile_detail_genre_18"].waitForExistence(timeout: 5),
                      "detail metadata should finish loading")
        let year = app.buttons["mobile_detail_year"]
        XCTAssertTrue(year.exists, "the loaded header should expose its year action")

        let poster = app.descendants(matching: .any)["mobile_detail_poster"]
        XCTAssertTrue(poster.waitForExistence(timeout: 2), "the loaded header must retain its poster")
        XCTAssertEqual(poster.frame.width, expectedWidth, accuracy: 1)
        XCTAssertEqual(poster.frame.height, expectedWidth * 1.5, accuracy: 1)

        XCTAssertGreaterThanOrEqual(year.frame.minX, poster.frame.maxX + expectedGap - 1)
        XCTAssertLessThan(year.frame.minY, poster.frame.maxY)
    }

    private func selectProductionTab(_ identifier: String, label: String, in app: XCUIApplication) {
        let identified = app.descendants(matching: .any)["mobile_tab_\(identifier)"]
        if identified.waitForExistence(timeout: 2), identified.isHittable {
            identified.tap()
        } else {
            let button = app.tabBars.buttons[label]
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            button.tap()
        }
    }
}

private enum MobileFixture: String {
    case local
    case owner
    case kid
    case playback
}

private enum ProductionLayout: String {
    case compact
    case regular
}
