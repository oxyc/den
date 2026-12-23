import XCTest

/// Settings-area behavioral UITests, split out of `ScreenUITests` to keep that file within
/// the type/file length budgets. Extensions of the same `XCTestCase` subclass run identically.
@MainActor
extension ScreenUITests {
    // UI-02 — settings screens use the SettingsScreen scaffold, so the title is a static header
    // (not a floating tvOS navigationTitle). Assert the static title renders on each.
    func test_settings_staticTitles() {
        for (link, title, screen) in [("den://settings/servers", "Servers", "add_server_screen"),
                                      ("den://settings/simkl", "SIMKL", "simkl_screen"),
                                      ("den://settings/tmdbKey", "TMDB Key", "tmdb_key_screen")] {
            let app = launch(deeplink: link)
            XCTAssertTrue(app.descendants(matching: .any)[screen].waitForExistence(timeout: 10), screen)
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 3), "static title: \(title)")
        }
    }

    // UI-05 — Plugins / Hidden Genres / Hidden Languages are now SettingsRoute cases, so they're
    // deep-linkable (and testable), not just reachable via a bare NavigationLink.
    func test_settings_deepLinks() {
        for (link, screen) in [("den://settings/plugins", "plugins_screen"),
                               ("den://settings/hiddenGenres", "hidden_genres_screen"),
                               ("den://settings/hiddenLanguages", "hidden_languages_screen")] {
            let app = launch(deeplink: link)
            XCTAssertTrue(app.descendants(matching: .any)[screen].waitForExistence(timeout: 10),
                          "\(link) should open \(screen)")
        }
    }

    // EPIC-companion-phone / COMP-06 — Settings → Link your phone deep-links to a screen that offers
    // the "Get a code" pairing affordance (the phone claims it to add to watchlist / add plugins).
    func test_settings_linkPhoneScreen() {
        let app = launch(deeplink: "den://settings/linkPhone")
        XCTAssertTrue(app.descendants(matching: .any)["link_phone_screen"].waitForExistence(timeout: 10),
                      "Link your phone screen renders")
        XCTAssertTrue(app.descendants(matching: .any)["get_link_code"].waitForExistence(timeout: 3),
                      "the Get a code affordance is present; focus=\(app.focusedIdentifier)")
    }

    // First launch of a build with no Den server asks for one before anything else, with focus on the screen and
    // every way on reachable with the remote.
    func test_firstRun_noServerAsksForServer() {
        let app = launch(extraArgs: ["--no-server"])
        XCTAssertTrue(app.descendants(matching: .any)["server_setup_screen"].waitForExistence(timeout: 10),
                      "the no-server launch opens on Connect to your Den")
        XCTAssertTrue(app.descendants(matching: .any)["server_setup_address"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["main_tabbar"].exists, "the shell waits for the answer")
        XCTAssertTrue(Remote.waitFocus(in: app) { !app.focusedIdentifier.isEmpty || !app.focusedLabel.isEmpty },
                      "something on the screen holds focus")
        XCTAssertTrue(Remote.press(.down, in: app, max: 8) { app.focusedLabel.contains("Add a source plugin") },
                      "the plugin path is reachable; focus=\(app.focusedIdentifier) \(app.focusedLabel)")
        skipServerSetup(app)
        XCTAssertTrue(app.descendants(matching: .any)["main_tabbar"].waitForExistence(timeout: 10),
                      "going on without a server opens the app")
    }

    // The second way on: add a source plugin by its address, in Settings › Plugins.
    func test_firstRun_addPluginOpensPlugins() {
        let app = launch(extraArgs: ["--no-server"])
        XCTAssertTrue(app.descendants(matching: .any)["server_setup_screen"].waitForExistence(timeout: 10))
        let onPlugin = { app.focusedLabel.contains("Add a source plugin") }
        XCTAssertTrue(Remote.press(.down, in: app, max: 8, until: onPlugin),
                      "focus=\(app.focusedIdentifier) \(app.focusedLabel)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["plugins_screen"].waitForExistence(timeout: 10),
                      "the plugin path lands on Settings › Plugins")
    }

    /// Goes on without a server from first launch's Connect to your Den.
    private func skipServerSetup(_ app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["server_setup_screen"].waitForExistence(timeout: 10))
        let onSkip = { app.focusedLabel.contains("Continue without a server") }
        XCTAssertTrue(Remote.press(.down, in: app, max: 8, until: onSkip),
                      "focus=\(app.focusedIdentifier) \(app.focusedLabel)")
        XCUIRemote.shared.press(.select)
    }

    // A build with no Den server can't link: the screen says so and keeps a focusable way to a server of one's own.
    func test_settings_linkPhoneScreenWithoutServer() {
        let app = launch(deeplink: "den://settings/linkPhone", extraArgs: ["--no-server"])
        skipServerSetup(app)
        XCTAssertTrue(app.descendants(matching: .any)["link_phone_screen"].waitForExistence(timeout: 10))
        let advanced = app.descendants(matching: .any)["link_no_server"]
        XCTAssertTrue(advanced.waitForExistence(timeout: 3), "the no-server row replaces Get a code")
        XCTAssertFalse(app.descendants(matching: .any)["get_link_code"].exists)
        // A Form row's focus lands on its cell, which carries the label rather than the link's identifier.
        let onRow = { app.focusedLabel.contains("Use your own server") }
        XCTAssertTrue(Remote.press(.down, in: app, max: 12, until: onRow)
                      || Remote.press(.up, in: app, max: 12, until: onRow),
                      "the row is reachable with the remote; focus=\(app.focusedIdentifier) \(app.focusedLabel)")
    }

    // #535 — Apple TV deliberately hands assistant onboarding to the Web administration surface,
    // while retaining its native durable-permission list/revoke screen.
    func test_settings_assistantOnboardingHandoff() {
        let app = launch(deeplink: "den://settings/assistants")
        XCTAssertTrue(app.descendants(matching: .any)["assistant_onboarding_handoff"]
            .waitForExistence(timeout: 10), "the Owner route exposes the Web onboarding handoff")
        XCTAssertTrue(app.staticTexts["Connect assistants on the web"].exists)
        let handoff = app.descendants(matching: .any)["assistant_onboarding_handoff"]
        XCTAssertTrue(Remote.press(.down, in: app, max: 4) { handoff.hasFocus }
                      || Remote.press(.up, in: app, max: 4) { handoff.hasFocus }
                      || Remote.waitFocus(in: app) { handoff.hasFocus },
                      "the handoff is reachable with the remote; focus=\(app.focusedIdentifier)")
    }

    func test_settings_assistantAuthorityFailureHasReachableRetry() {
        let app = launch(deeplink: "den://settings/assistants", extraArgs: ["--no-library-sync"])
        let retry = app.descendants(matching: .any)["retry_assistant_authority"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10),
                      "an unavailable library must not be presented as an empty permission list")
        XCTAssertTrue(Remote.press(.down, in: app, max: 5) { retry.hasFocus },
                      "Retry remains remotely reachable; focus=\(app.focusedIdentifier)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(retry.waitForExistence(timeout: 3), "a repeated failure remains recoverable")
    }

    func test_settings_assistantAuthorityRetryRecoversToAuthoritativeEmpty() {
        let app = launch(deeplink: "den://settings/assistants", extraArgs: ["--assistant-list-recovers"])
        let retry = app.descendants(matching: .any)["retry_assistant_authority"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 5) { retry.hasFocus })

        XCUIRemote.shared.press(.select)
        XCUIRemote.shared.press(.select)

        XCTAssertTrue(retry.waitForNonExistence(timeout: 3),
                      "one coalesced Retry must clear only after an authoritative empty readback")
        XCTAssertTrue(app.staticTexts["No assistant has been allowed to change or read this library."]
            .waitForExistence(timeout: 3))
    }

    // M5-10 — "Build diagnostics report" assembles + shows a real redacted bundle (was empty).
    func test_diagnostics_buildReport() {
        let app = launch(deeplink: "den://settings/diagnostics")
        XCTAssertTrue(app.descendants(matching: .any)["diagnostics_screen"].waitForExistence(timeout: 10), "diagnostics")
        let report = app.descendants(matching: .any)["diagnostics_bundle"]
        var built = false
        for _ in 0..<6 where !built {
            XCUIRemote.shared.press(.select)
            if report.waitForExistence(timeout: 1) { built = true; break }
            XCUIRemote.shared.press(.down)
        }
        XCTAssertTrue(built, "the report is built + shown; focus=\(app.focusedIdentifier)")
    }

    // CC-12 — with a PIN set, selecting a higher maturity ceiling prompts for the PIN (it was
    // changeable with no auth). Verify/wrong-PIN logic is proven in ParentalControlsTests.
    func test_parental_pinGatesCeiling() {
        let app = XCUIApplication()
        // Parental controls are their own Settings screen, not a section inside Advanced.
        app.launchArguments += ["--uitesting", "--parental-pin", "--deeplink", "den://settings/parentalControls"]
        app.launch()
        let ceiling = app.descendants(matching: .any)["maturity_r"]
        XCTAssertTrue(ceiling.waitForExistence(timeout: 10), "maturity rows render")
        // Selecting a ceiling with a PIN set must ask for the PIN instead of applying the change.
        // Asserted on the prompt itself rather than on the section's footer text: that footer is the last
        // thing in the form, tvOS 27 lays the rows out taller, and it now sits below the fold with only
        // disabled buttons after it — so nothing can scroll it into view and it never renders.
        // Walked by LABEL: the focusable element is the row's cell, which carries no identifier of its
        // own — maturity_r sits on the button inside it, so focusedIdentifier is empty on these rows.
        XCTAssertTrue(Remote.press(.down, in: app, max: 12) { app.focusedLabel == "R" },
                      "reach the R row; focus=\(app.focusedLabel)")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["parental_pin_field"].waitForExistence(timeout: 3),
                      "the maturity ceiling is PIN-protected")
        XCTAssertTrue(app.descendants(matching: .any)["parental_unlock"].exists, "and offers to unlock with it")
    }

    // CC-09 — a below-min-version remote config blocks the app with the update gate (the config
    // was fetched but never applied).
    func test_config_updateGate() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--config-gate"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["update_gate"].waitForExistence(timeout: 10),
                      "below-min config blocks with the update gate")
        // Deliver through the OS after the hard surface is live. A launch argument would only be consumed by
        // `tabs.onAppear`, and hard config deliberately never mounts that subtree, so it did not exercise ingress.
        XCUIDevice.shared.system.open(URL(string: "den://play/mp4")!)
        usleep(300_000)
        XCTAssertFalse(app.descendants(matching: .any)["player_view"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["main_tabbar"].exists,
                       "remote focus has no underlying tab controls while the hard gate is active")
        XCTAssertFalse(app.descendants(matching: .any)["top_shelf_clear_retry"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["offline_banner"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["companion_toast"].exists)
        XCUIRemote.shared.press(.down)
        XCUIRemote.shared.press(.right)
        XCTAssertFalse(app.focusedElement.exists,
                       "the mandatory update surface exposes no underlying or recovery focus target")
    }

    func test_config_foregroundRefreshRetiresPlayerAndContentRuntime() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--config-hard-on-foreground",
                                "--deeplink", "den://play/mp4"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["player_view"].waitForExistence(timeout: 10),
                      "the first allowed config admits the real startup playback path")

        XCUIRemote.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()

        XCTAssertTrue(app.descendants(matching: .any)["update_gate"].waitForExistence(timeout: 10),
                      "foreground refresh applies the new mandatory update")
        XCTAssertFalse(app.descendants(matching: .any)["player_view"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["main_tabbar"].exists)
        for identifier in ["top_shelf_clear_retry", "offline_banner", "download_ready_toast",
                           "companion_toast", "library_format_banner", "library_notice"] {
            XCTAssertFalse(app.descendants(matching: .any)[identifier].exists,
                           "hard refresh must remove \(identifier)")
        }
        XCUIRemote.shared.press(.down)
        XCTAssertFalse(app.focusedElement.exists, "no content or recovery control remains focusable")
    }

    // M5-05 — Advanced settings has an editable den-edge URL field (was read-only text).
    func test_settings_denEdgeURLEditable() {
        let app = launch(deeplink: "den://settings/advanced")
        XCTAssertTrue(app.descendants(matching: .any)["den_edge_custom_toggle"].waitForExistence(timeout: 10),
                      "the custom-server toggle is present")
        // Hidden by default — the URL field only appears once you opt into a custom server.
        XCTAssertFalse(app.descendants(matching: .any)["den_edge_url_field"].exists,
                       "the den-edge URL field is hidden until custom server is on")
        // Match the focused row by LABEL. Inside a tvOS Form the node that takes focus is the row wrapper,
        // which carries no identifier — `.accessibilityIdentifier` on the Toggle lands on an inner node
        // instead. So `focusedIdentifier` is always "" here and even `toggle.hasFocus` is false while the
        // row is plainly focused. The identifier is still asserted above; this checks focus reaches it.
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedLabel == "Use a custom server" },
                      "focus the custom-server toggle")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["den_edge_url_field"].waitForExistence(timeout: 3),
                      "the URL field appears once custom server is on")
    }

    // M5-09 — the TMDB key entry screen renders with a real field + Save (empty-states pointed
    // here but there was no field). Validate/store behaviour is proven in TMDBKeyTests.
    func test_settings_tmdbKeyScreen() {
        let app = launch(deeplink: "den://settings/tmdbKey")
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_key_screen"].waitForExistence(timeout: 10), "TMDB key screen")
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_key_field"].waitForExistence(timeout: 3), "key field present")
        XCTAssertTrue(app.descendants(matching: .any)["tmdb_key_save"].exists, "Save action present")
    }

    // M2-08 — the servers screen renders and Connect is gated by real validation (not a no-op
    // button); the connect/persist behaviour is proven in AddServerModelTests.
    func test_addServer_screenAndValidation() {
        let app = launch(deeplink: "den://settings/servers")
        XCTAssertTrue(app.descendants(matching: .any)["add_server_screen"].waitForExistence(timeout: 10),
                      "servers screen renders")
        XCTAssertTrue(app.descendants(matching: .any)["connect_server_button"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.descendants(matching: .any)["connect_server_button"].isEnabled,
                       "Connect is disabled until a URL + credentials are entered")
    }
}
