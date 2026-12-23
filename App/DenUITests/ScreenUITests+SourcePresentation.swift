import XCTest

extension ScreenUITests {
    func test_sources_incompatiblePresentationRequiresUpdate() {
        let app = launch(
            deeplink: "den://sources/movie/550", extraArgs: ["--source-update-required"]
        )
        XCTAssertTrue(app.staticTexts["Update Required"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Update Den to use these sources."].exists)
        XCTAssertFalse(app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'source_'")).firstMatch.exists,
                       "incompatible source rows are never interpreted")
    }
}
