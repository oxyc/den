import XCTest

/// The TMDB attribution is a compliance requirement, so its content and its remote
/// reachability are proven through the real Settings route rather than by the container identifier alone.
@MainActor
final class AttributionUITests: XCTestCase {
    override func setUp() { super.setUp(); continueAfterFailure = false }

    func test_settingsAttributionIsReachableByRemoteAndCarriesTheRequiredContent() {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--deeplink", "den://settings"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["tab_settings"].waitForExistence(timeout: 12), "Settings root")

        // The attribution is the last row of the list; the focus engine must be able to land on it, because tvOS
        // scrolls a List by focus and cannot show anything past the last focusable element.
        XCTAssertTrue(Remote.press(.down, in: app, max: 80) { app.focusedIdentifier == "tmdb_attribution" },
                      "the remote reaches the attribution row; focused=\(app.focusedIdentifier)")

        let row = app.focusedElement
        XCTAssertTrue(row.isHittable, "the focused attribution row is on screen, not clipped below the fold")
        let text = ([row.label] + row.descendants(matching: .any).allElementsBoundByIndex.map(\.label))
            .joined(separator: "\n")
        XCTAssertTrue(app.images["The Movie Database (TMDB)"].exists, "TMDB logo accessibility label")
        XCTAssertTrue(text.contains(
            "This product uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB."
        ), "TMDB non-endorsement statement; got: \(text)")
        // Credits spell their link address out after the statement, so match the statement's opening words.
        XCTAssertTrue(text.contains("Streaming availability by JustWatch"), "JustWatch credit; got: \(text)")
        XCTAssertTrue(text.contains("TV schedule data from TVmaze"), "representative source credit; got: \(text)")
    }
}
