import XCTest

/// M0-04 — the 5-tab shell navigation, the template later UI tickets copy.
/// Runs against `--uitesting` (MockDiscovery → deterministic, offline).
@MainActor
final class ShellUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func launch(_ extraArgs: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--reset-profiles"] + extraArgs
        app.launch()
        return app
    }

    private var personMissingKeyArguments: [String] {
        ["--uitesting", "--profiles", "--preview-kid", "--parental-pin",
         "--mock-mode", "person-missing-key", "--deeplink", "den://person/500"]
    }

    // AC2 — each tab's content loads + a known element gains focus.
    func test_shell_homeContentFocuses() {
        let app = launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        // Home leads with the full-height featured hero; the poster rows live below it in a LazyVStack,
        // so off-screen rows aren't instantiated. Walk focus down into them (the idiomatic tvOS pattern)
        // — reaching + focusing a poster proves Home rendered its content.
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("poster_") },
                      "a Home poster should be reachable + focusable; focused=\(app.focusedIdentifier)")
    }

    // AC1 — all five tabs reachable + selectable via XCUIRemote.
    func test_shell_navigatesAllTabs() {
        let app = launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        // Move focus up to the tab bar (launches on Home).
        XCTAssertTrue(Remote.press(.up, in: app) {
            ["Home", "Movies", "Series", "Watchlist"].contains(app.focusedLabel)
        }, "should reach the tab bar")

        // Walk right through the labelled tabs. Order is: Search · Home · Movies ·
        // Series · Watchlist · (Settings cog). Search + Settings are icon-only, so we
        // assert the labelled middle tabs here (Search/Settings have dedicated tests).
        for tab in ["Movies", "Series", "Watchlist"] {
            XCTAssertTrue(Remote.press(.right, in: app) { app.focusedLabel == tab },
                          "tab \(tab) should be reachable; focused=\(app.focusedLabel)")
        }
    }

    // The icon-only tabs (Search, the Settings cog) still carry names, so VoiceOver says "Search" and
    // "Settings" rather than the symbol names.
    func test_shell_iconOnlyTabsAreNamed() {
        let app = launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" }, "should reach the Home tab")
        XCTAssertTrue(Remote.press(.left, in: app) { app.focusedLabel == "Search" },
                      "the Search tab is named; focused=\(app.focusedLabel)")
        for _ in 0..<5 { XCUIRemote.shared.press(.right) }
        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedLabel == "Settings" },
                      "the Settings tab is named; focused=\(app.focusedLabel)")
    }

    // AC3 — deep link lands on the right tab without focus-walking.
    func test_shell_deepLinkOpensSearchTab() {
        let app = launch(["--deeplink", "den://tab/search"])
        // The Search screen identifies the tab (the inline TextField replaced the .searchable bar,
        // so there's no longer a UIKit searchField to match).
        let searchTab = app.descendants(matching: .any)["tab_search"]
        XCTAssertTrue(searchTab.waitForExistence(timeout: 10),
                      "den://tab/search should open the Search tab")
    }

    // Two-stage Menu floor (VX-15 #2): Menu on a non-Home tab returns to Home before it can exit
    // the app — it must NOT quit, and Home content must reappear.
    func test_shell_menuOnNonHomeTabReturnsToHome() {
        let app = launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        // Reach the tab bar, focus Movies, and switch to it.
        XCTAssertTrue(Remote.press(.up, in: app) {
            ["Home", "Movies", "Series", "Watchlist"].contains(app.focusedLabel)
        }, "should reach the tab bar")
        XCTAssertTrue(Remote.press(.right, in: app) { app.focusedLabel == "Movies" },
                      "Movies tab should be reachable")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["tab_movies"].waitForExistence(timeout: 10),
                      "Movies content should show")

        // Menu → back to Home (the floor), not an app exit.
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5),
                      "Menu on a non-Home tab must not exit the app")
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10),
                      "Menu on a non-Home tab returns to Home")
    }

    // Poster → detail navigation (the flow every browse screen relies on).
    func test_shell_posterOpensDetail() {
        let app = launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        // Scroll down past the featured hero into the poster rows (lazy → only built once on-screen),
        // focusing a poster, then select it.
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("poster_") },
                      "a poster should take focus; focused=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)

        let detailTitle = app.staticTexts["detail_title"]
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 10), "selecting a poster opens detail")
    }

    // Profiles are absent by default. When the explicit test gate is on, the active avatar in the tab chrome opens
    // the switcher; ordinary launch still lands directly on Home rather than presenting a picker.
    func test_profilesControlOpensOnDemandSwitcher() {
        let app = launch(["--profiles", "--preview-kid", "--parental-pin"])
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10),
                      "profiles must not replace ordinary launch with a picker")
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" }, "should reach the tab bar")
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedLabel == "Owner profile" },
                      "the active profile control should be in the tab chrome; focused=\(app.focusedLabel)")
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.descendants(matching: .any)["profile_switcher"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["profile_owner"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["profile_kid"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["profile_visitor"].exists)
    }

    // #547 — a restricted Person page can hit Owner-owned missing metadata. Its action must hand off to the
    // PIN-gated switcher, and the persisted Owner replacement must expose the real key onboarding on the same route.
    func test_restrictedPersonMissingKeyHandsOffToOwnerOnboarding() {
        let app = launch(["--profiles", "--preview-kid", "--active-kid", "--parental-pin",
                          "--mock-mode", "person-missing-key", "--deeplink", "den://person/500"])
        XCTAssertTrue(app.descendants(matching: .any)["person_detail_500"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "Kid profile")).firstMatch
            .waitForExistence(timeout: 10), "the controlled launch must restore the persisted Kid selection")

        XCTAssertTrue(app.staticTexts[
            "Switch to the Owner profile to add a TMDB key or connect a Plex or Jellyfin server."
        ].waitForExistence(timeout: 5))
        let handoff = app.buttons["Switch to Owner"]
        XCTAssertTrue(handoff.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Connect Plex or Jellyfin"].exists,
                       "restricted metadata recovery must not retain a second dead Owner route")
        XCTAssertTrue(Remote.press(.down, in: app, max: 5) { handoff.hasFocus }
                      || Remote.waitFocus(in: app) { handoff.hasFocus })
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.descendants(matching: .any)["profile_switcher"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 4) {
            ["Owner", "Kid", "Visitor"].contains(app.focusedLabel)
        }, "programmatic handoff must let focus enter the profile-card row; focused=\(app.focusedLabel)")
        XCTAssertTrue(Remote.press(.left, in: app, max: 4) { app.focusedLabel == "Owner" })
        XCUIRemote.shared.press(.select)
        let pin = app.secureTextFields.firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        XCUIRemote.shared.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        pin.typeText("1234")
        XCTAssertTrue(app.descendants(matching: .any)["profile_switcher"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "Owner profile")).firstMatch
            .waitForExistence(timeout: 10), "the role replacement must commit and remain selected")

        app.terminate()
        app.launchArguments = personMissingKeyArguments
        app.launch()

        XCTAssertTrue(app.descendants(matching: .any)["person_detail_500"].waitForExistence(timeout: 10))
        let addKey = app.buttons["Add TMDB key"]
        XCTAssertTrue(addKey.waitForExistence(timeout: 5),
                      "the durable Owner replacement gets the real onboarding action")
        XCTAssertTrue(Remote.press(.down, in: app, max: 5) { addKey.hasFocus }
                      || Remote.waitFocus(in: app) { addKey.hasFocus })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_key_screen"].waitForExistence(timeout: 10))
    }

    // The missing-key classification above must not turn an ordinary Person transport failure into onboarding.
    func test_personTransportFailureRetainsRetry() {
        let app = launch(["--mock-mode", "error", "--deeplink", "den://person/500"])
        XCTAssertTrue(app.descendants(matching: .any)["person_detail_500"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons[
            "Couldn’t load. Couldn’t reach TMDB. Check your connection. Retry."
        ].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Add TMDB key"].exists)
    }

    // Regression: profile config bootstrap belongs above the gated content subtree. When it lived inside `tabs`,
    // a remembered Visitor rendered the opening screen, which prevented tabs (and its bootstrap task) from existing.
    func test_rememberedVisitorRelaunchesWithoutPickerOrDeadlock() {
        let app = launch(["--profiles", "--parental-pin"])
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" })
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedLabel == "Owner profile" })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["profile_switcher"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.right, in: app, max: 5) { app.focusedLabel == "Visitor" })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10))

        app.terminate()
        app.launchArguments = ["--uitesting", "--profiles", "--parental-pin"]
        app.launch()

        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10),
                      "remembered Visitor must finish config/profile bootstrap instead of staying on Opening profile")
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" })
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedLabel == "Visitor profile" },
                      "the same Visitor visit should be active after relaunch")
    }

    func test_kidExitAutoSubmitsOnFourthPINDigit() {
        let app = launch(["--profiles", "--preview-kid", "--parental-pin"])
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" })
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedLabel == "Owner profile" })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["profile_switcher"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedLabel == "Kid" })
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" })
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedLabel == "Kid profile" })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(Remote.press(.left, in: app, max: 4) { app.focusedLabel == "Owner" })
        XCUIRemote.shared.press(.select)

        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCUIRemote.shared.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        field.typeText("9999")
        XCTAssertTrue(app.staticTexts["Wrong PIN."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "wrong PIN should clear and refocus the entry")
        field.typeText("1234")
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10),
                      "the fourth digit should submit without focusing the fallback button")
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" })
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedLabel == "Owner profile" })
    }

    // A Kid's Home draws den-atlas's reviewed rows and no general one; without that service it offers Retry instead.
    func test_kidHomeDrawsReviewedRowsOnly() {
        let kid = ["--profiles", "--preview-kid", "--active-kid", "--parental-pin"]
        var app = launch(kid + ["--mock-kids-home"])
        XCTAssertTrue(app.staticTexts["row_Gentle Stories"].waitForExistence(timeout: 15))
        attachScreenshot(of: app, named: "kids-home")
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier.hasPrefix("poster_") },
                      "a reviewed title should be reachable; focused=\(app.focusedIdentifier)")
        attachScreenshot(of: app, named: "kids-home-rows")
        XCTAssertFalse(app.staticTexts["row_Trending This Week"].exists)

        app.terminate()
        app = launch(kid)
        // By its label: the tab's identifier stands in for the error page's own.
        let retry = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Retry'")).firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 15))
        attachScreenshot(of: app, named: "kids-home-unreachable")
        XCTAssertFalse(app.staticTexts["row_Trending This Week"].exists)
    }

    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func test_kidHasPersonalSettingsWithoutHouseholdAdministration() {
        let app = launch(["--profiles", "--preview-kid", "--parental-pin"])
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" })
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedLabel == "Owner profile" })
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["profile_switcher"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.right, in: app, max: 4) { app.focusedLabel == "Kid" })
        XCUIRemote.shared.press(.select)

        let activeKid = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Kid profile")).firstMatch
        XCTAssertTrue(activeKid.waitForExistence(timeout: 10),
                      "wait for Kid activation before navigating its rebuilt tab bar")
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.up, in: app) { app.focusedLabel == "Home" })
        let gate = app.descendants(matching: .any)["kid_settings_gate"]
        XCTAssertTrue(Remote.press(.right, in: app, max: 10) { gate.exists },
                      "Kid should reach PIN-gated personal Settings; focused=\(app.focusedLabel)")
        XCTAssertFalse(app.descendants(matching: .any)["audio_language_link"].exists,
                       "personal settings stay closed before the Owner PIN")

        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCUIRemote.shared.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        field.typeText("1234")

        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["audio_language_link"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["profile_content_policy_read_only"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["link_phone_link"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["parental_controls_link"].exists)
    }
}
