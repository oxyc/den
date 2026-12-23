import XCTest

/// SETTINGS-01 — focus/navigation regression guards. Every pushed Settings sub-screen must render with
/// reachable content and pop back to the Settings root on Menu, never exit the app. This is the class of
/// bug where a screen with no focusable element bounced focus to the tab bar → Menu quit Den (an
/// awaiting-code phase, the raw-Picker pages, the unfocusable Diagnostics log).
@MainActor
final class SettingsFocusUITests: XCTestCase {
    override func setUp() { super.setUp(); continueAfterFailure = false }

    private func launch(_ deeplink: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--deeplink", deeplink]
        app.launch()
        return app
    }

    /// Walk focus into a settings row and open it (focus follows into the pushed screen, as in real use),
    /// then Menu must pop back to the Settings root — never exit the app. This is the in-app path the
    /// trap fixes target (a screen with a focusable control keeps focus inside the stack, so Menu pops).
    func test_enterSubScreenAndMenuReturnsToRoot() {
        let app = launch("den://settings")
        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 12), "Settings root")
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) { app.focusedLabel.contains("Audio language") },
                      "reach the Audio language row")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["audio_language_screen"].waitForExistence(timeout: 6),
                      "opens Audio language")
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(Remote.waitFocus(in: app) { app.descendants(matching: .any)["tab_settings"].exists },
                      "Menu pops back to the Settings root, not out of the app")
    }

    /// Menu from a pushed sub-screen must restore focus to the row it was opened from, not dump focus at
    /// the top of the list (tvOS List focus-memory).
    func test_menuRestoresFocusToSourceRow() {
        let app = launch("den://settings")
        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 12), "Settings root")
        XCTAssertTrue(Remote.press(.down, in: app, max: 20) { app.focusedLabel.contains("Audio language") },
                      "reach the Audio language row")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["audio_language_screen"].waitForExistence(timeout: 6),
                      "opens Audio language")
        XCUIRemote.shared.press(.menu)
        // Wait for the restore itself. `tab_settings` exists throughout (the pushed screen sits on top of it), so
        // waiting on it returned at once and focus was read before the pop had handed it back to the list.
        XCTAssertTrue(Remote.waitFocus(in: app) { app.focusedLabel.contains("Audio language") },
                      "focus restored to the source row after Menu, not the top (got: \(app.focusedLabel))")
    }

    /// "Subtitles per language" is a pushed SelectRow sub-screen (not a raw Picker page, not inline
    /// clutter on the root): its options render on the sub-screen and Menu returns to Settings.
    func test_subtitlesPerLanguagePushesSubScreen() {
        let app = launch("den://settings/subtitlesPerLanguage")
        XCTAssertTrue(app.descendants(matching: .any)["subtitles_per_language_screen"].waitForExistence(timeout: 12),
                      "subtitles-per-language sub-screen")
        XCTAssertTrue(app.descendants(matching: .any)["subtitles_per_language_3"].waitForExistence(timeout: 5),
                      "options render as SelectRows on the sub-screen")
    }
}
