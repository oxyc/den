import XCTest

/// Rendering benchmarks: each main screen driven with the remote, animations on, under XCTest's clock, CPU and
/// memory metrics. Run with `make perf-ui` (`make verify` skips this class), which prints one `render-perf:` line
/// per screen with its hitch ratio against a budget. Nothing here fails on a number: timing on a shared simulator is
/// too noisy to gate on.
///
/// The hitch ratio comes from the app's own display-link monitor, not XCTest: on the tvOS 27 simulator
/// `XCTHitchMetric` and `XCTOSSignpostMetric.scrollingAndDecelerationMetric` report nothing (focus-driven scrolling
/// emits no scroll signposts). Under `--render-benchmark` the app logs a `perf: screen` line for each visit, which
/// backgrounding it at the end of the test writes for the screen measured.
@MainActor
final class RenderingPerfUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func test_perf_home() {
        let app = launch("den://tab/home")
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a Home poster row")
        measureScreen(app) { Self.browseRows() }
    }

    /// Paging Home's billboard with Left/Right on its Details button: each press slides the next title in.
    func test_perf_home_billboard_paging() {
        let app = launch("den://tab/home")
        XCTAssertTrue(Remote.press(.down, in: app, max: 5) { app.focusedIdentifier == "featured_details" },
                      "reach the billboard's Details button")
        // Into the title and back: Home's visit starts again on the return, so launch is left out of it.
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail renders")
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.buttons["featured_details"].waitForExistence(timeout: 10), "back on Home")
        // Out and back, so every iteration ends on the slide it began on.
        measureScreen(app) {
            Self.repeatPress(.right, 2)
            Self.repeatPress(.left, 2)
        }
    }

    func test_perf_movies() {
        let app = launch("den://tab/movies")
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a Movies poster row")
        measureScreen(app) { Self.browseRows() }
    }

    func test_perf_series() {
        let app = launch("den://tab/series")
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a Series poster row")
        measureScreen(app) { Self.browseRows() }
    }

    func test_perf_watchlist() {
        let app = launch("den://tab/watchlist", ["--watchlist-layout"])
        XCTAssertTrue(app.staticTexts["Continue Watching"].waitForExistence(timeout: 10))
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a Watchlist poster")
        measureScreen(app) {
            Self.repeatPress(.down, 4)
            Self.repeatPress(.up, 4)
        }
    }

    func test_perf_search() {
        let app = launch("den://tab/search")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "search field exists")
        XCUIRemote.shared.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        // Type a word a key at a time, as a remote does, then take it back out so every iteration starts empty.
        measureScreen(app) {
            for character in "mock" { field.typeText(String(character)) }
            _ = app.descendants(matching: .any)["search_results"].waitForExistence(timeout: 5)
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        }
    }

    func test_perf_title() {
        let app = launch("den://media/movie/1")
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail renders")
        measureScreen(app) {
            Self.repeatPress(.down, 4)
            Self.repeatPress(.up, 4)
        }
    }

    /// A title opened from Home, with library writes landing while it is on screen: Home sits beneath it in the
    /// navigation stack, and its render count in this visit's `perf: screen title` line should stay at zero.
    func test_perf_title_over_home() {
        let app = launch("den://tab/home")
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a Home poster row")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.staticTexts["detail_title"].waitForExistence(timeout: 10), "detail renders")
        XCTAssertTrue(Remote.press(.down, in: app, max: 5) { app.focusedIdentifier.hasSuffix("_button") },
                      "reach the actions")
        XCTAssertTrue(Remote.press(.right, in: app, max: 8) { app.focusedIdentifier == "watchlist_button" }
                      || Remote.press(.left, in: app, max: 8) { app.focusedIdentifier == "watchlist_button" },
                      "focus Watchlist")
        // Each press is a library write: on, then off, so every iteration ends where it began.
        measureScreen(app) { Self.repeatPress(.select, 2) }
    }

    /// Moving along the tab bar, through every main screen and back, with a library the size of the owner's TV. The
    /// whole journey is one `perf: screen tabs` line (`--perf-journey`): each switch builds or re-shows a screen.
    func test_perf_tabs() {
        // Measured from the first arrival on Movies, so launch is left out.
        let app = launch("den://tab/home", ["--large-library", "--perf-journey", "tabs", "--perf-journey-from", "movies"])
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a Home poster row")
        XCTAssertTrue(Remote.press(.up, in: app, max: 25) { app.focusedLabel == "Home" }, "reach the tab bar")
        Self.switchTab(.right, from: "home", to: "movies", in: app)
        Self.switchTab(.left, from: "movies", to: "home", in: app)
        // Each press waits for its switch to finish: tvOS selects a tab only once focus rests on it, so presses
        // fired back to back crossed Series, Watchlist and Search without ever showing them.
        measureScreen(app) {
            for (button, from, to) in [(XCUIRemote.Button.right, "home", "movies"), (.right, "movies", "series"),
                                       (.right, "series", "watchlist"), (.left, "watchlist", "series"),
                                       (.left, "series", "movies"), (.left, "movies", "home"),
                                       (.left, "home", "search"), (.right, "search", "home")] {
                Self.switchTab(button, from: from, to: to, in: app)
            }
        }
    }

    /// Press toward a tab and wait until the switch has finished: UIKit adds the new tab's screen when its transition
    /// starts and removes the old one when it ends, and each screen carries its tab's identifier (`tab_<name>`).
    private static func switchTab(_ button: XCUIRemote.Button, from: String, to: String, in app: XCUIApplication) {
        XCUIRemote.shared.press(button)
        let shown = app.descendants(matching: .any).matching(identifier: "tab_\(to)").firstMatch
        let left = app.descendants(matching: .any).matching(identifier: "tab_\(from)").firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 10), "\(to) shows")
        XCTAssertTrue(left.waitForNonExistence(timeout: 10), "\(from) has gone")
    }

    /// Watchlist with a Watched grid the size of the owner's, scrolled into and back out, then left for Series.
    func test_perf_watchlist_large() {
        let app = launch("den://tab/watchlist", ["--large-library", "--perf-journey", "watchlist-large",
                                                 "--perf-journey-from", "series"])
        XCTAssertTrue(app.staticTexts["Watched"].waitForExistence(timeout: 15), "the Watched grid renders")
        // Out to Series and back: the journey is measured from there, so launch is left out of it.
        XCTAssertTrue(Remote.press(.up, in: app, max: 25) { app.focusedLabel == "Watchlist" }, "reach the tab bar")
        Self.switchTab(.left, from: "watchlist", to: "series", in: app)
        Self.switchTab(.right, from: "series", to: "watchlist", in: app)
        XCTAssertTrue(Remote.press(.down, in: app, max: 25) { app.focusedIdentifier.hasPrefix("poster_") },
                      "reach a Watchlist poster")
        measureScreen(app) {
            Self.repeatPress(.down, 6)
            Self.repeatPress(.up, 12)     // up into the tab bar
            Self.switchTab(.left, from: "watchlist", to: "series", in: app)
            Self.switchTab(.right, from: "series", to: "watchlist", in: app)
            Self.repeatPress(.down, 1)
        }
    }

    // MARK: - Driving

    private func launch(_ deeplink: String, _ extraArgs: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--render-benchmark", "--deeplink", deeplink] + extraArgs
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        return app
    }

    /// Down through the rows and back, then along one row and back: the vertical and horizontal scrolls a viewer
    /// makes, ending where it began so every iteration measures the same thing.
    private static func browseRows() {
        repeatPress(.down, 4)
        repeatPress(.right, 6)
        repeatPress(.left, 6)
        repeatPress(.up, 4)
    }

    private static func repeatPress(_ button: XCUIRemote.Button, _ times: Int) {
        for _ in 0..<times { XCUIRemote.shared.press(button) }
    }

    /// Three measured iterations, then the app is sent to the background so it logs the visit just measured.
    private func measureScreen(_ app: XCUIApplication, _ block: () -> Void) {
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        // XCTHitchMetric is kept for a runtime that reports it; on the tvOS 27 simulator it records nothing.
        measure(metrics: [XCTHitchMetric(application: app), XCTClockMetric(), XCTCPUMetric(application: app),
                          XCTMemoryMetric(application: app)],
                options: options, block: block)
        XCUIRemote.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackgroundSuspended, timeout: 10)
                      || app.wait(for: .runningBackground, timeout: 1), "the app leaves the foreground")
    }
}
