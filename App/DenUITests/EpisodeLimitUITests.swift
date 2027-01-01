import XCTest

/// A Kid past "two episodes, then stop": the message in place of the episode, and the Owner PIN's way on.
@MainActor
final class EpisodeLimitUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    private func launch(_ extraArgs: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--reset-profiles", "--profiles", "--preview-kid", "--active-kid",
                                "--parental-pin"] + extraArgs
        app.launch()
        return app
    }

    func test_stoppedEpisodeStartsWithTheOwnerPIN() {
        let app = launch(["--episode-limit-reached", "--deeplink", "den://season/tv/101/1"])
        playFirstEpisode(app)
        XCTAssertTrue(app.buttons["episode_limit_more"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["player_view"].exists)
        attachScreenshot(of: app, named: "episode-limit")

        XCTAssertTrue(Remote.press(.right, in: app) { app.focusedIdentifier == "episode_limit_more" })
        XCUIRemote.shared.press(.select)
        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        attachScreenshot(of: app, named: "episode-limit-pin")
        XCUIRemote.shared.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        field.typeText("9999")
        XCTAssertTrue(app.staticTexts["Wrong PIN."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["player_view"].exists)
        field.typeText("1234")
        XCTAssertTrue(app.descendants(matching: .any)["player_view"].waitForExistence(timeout: 15))
    }

    func test_messageLeadsBackToHome() {
        let app = launch(["--episode-limit-reached", "--deeplink", "den://season/tv/101/1"])
        playFirstEpisode(app)
        XCTAssertTrue(app.buttons["episode_limit_home"].waitForExistence(timeout: 10))
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.descendants(matching: .any)["tab_home"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["episode_limit_home"].exists)
    }

    func test_settingIsOnInTheKidsOwnSettings() {
        let app = launch(["--deeplink", "den://settings"])
        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15), "the setting is behind the Owner PIN")
        XCUIRemote.shared.press(.select)
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        field.typeText("1234")
        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 10))
        // By its label: a Form row takes focus without its control's identifier.
        XCTAssertTrue(Remote.press(.down, in: app, max: 30) { app.focusedLabel == "Stop after two episodes" })
        attachScreenshot(of: app, named: "episode-limit-setting")
    }

    private func playFirstEpisode(_ app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["episode_1"].waitForExistence(timeout: 15))
        XCTAssertTrue(Remote.press(.down, in: app) { app.focusedIdentifier == "episode_1" })
        XCUIRemote.shared.press(.select)
    }

    private func attachScreenshot(of app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
