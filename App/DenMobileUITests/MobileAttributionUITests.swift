import XCTest

/// The TMDB attribution is a compliance requirement. Through the production Settings host in
/// the compact and regular layouts, at accessibility text size and in every shipped language, the logo, the
/// non-endorsement statement and the link must all be present and scrollable into view.
@MainActor
final class MobileAttributionUITests: XCTestCase {
    private struct Case {
        let layout: String
        let language: String?
        let accessibilityTextSize: Bool
        let logo: String
        let statement: String
        let link: String
    }

    private static let english = (
        logo: "The Movie Database (TMDB)",
        statement: "This product uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB.",
        link: "Visit themoviedb.org"
    )

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testSettingsAttributionIsReachableAndCompleteOnEveryLayoutAndLanguage() {
        let en = Self.english
        let cases = [
            Case(layout: "compact", language: nil, accessibilityTextSize: false,
                 logo: en.logo, statement: en.statement, link: en.link),
            Case(layout: "regular", language: nil, accessibilityTextSize: false,
                 logo: en.logo, statement: en.statement, link: en.link),
            Case(layout: "compact", language: nil, accessibilityTextSize: true,
                 logo: en.logo, statement: en.statement, link: en.link),
            Case(layout: "compact", language: "es", accessibilityTextSize: false,
                 logo: "La base de datos de películas (TMDB)",
                 statement: "Este producto utiliza TMDB y las API TMDB, pero no está respaldado, certificado ni "
                     + "aprobado de ningún otro modo por TMDB.",
                 link: "Visita themoviedb.org"),
            Case(layout: "compact", language: "sv", accessibilityTextSize: false,
                 logo: "Filmdatabasen (TMDB)",
                 statement: "Denna produkt använder TMDB och TMDB API:er men är inte godkänd, certifierad eller på "
                     + "annat sätt godkänd av TMDB.",
                 link: "Besök themoviedb.org"),
        ]
        for scenario in cases {
            let name = "\(scenario.layout)/\(scenario.language ?? "en")/ax=\(scenario.accessibilityTextSize)"
            let app = launch(scenario)
            openSettings(in: app)

            let attribution = app.descendants(matching: .any).matching(identifier: "mobile_tmdb_attribution")
                .firstMatch
            reveal(attribution, in: app, name: name)
            func inside(_ label: String) -> XCUIElement {
                app.descendants(matching: .any).matching(identifier: "mobile_tmdb_attribution")
                    .matching(NSPredicate(format: "label == %@", label)).firstMatch
            }
            XCTAssertTrue(inside(scenario.logo).exists, "\(name): TMDB logo label")
            XCTAssertTrue(inside(scenario.statement).exists, "\(name): TMDB statement")
            XCTAssertTrue(inside(scenario.link).exists, "\(name): TMDB link")
            app.terminate()
        }
    }

    private func launch(_ scenario: Case) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
        app.launchArguments += [
            "--uitesting", "--mobile-production-smoke", scenario.layout, "-ApplePersistenceIgnoreState", "YES",
        ]
        if let language = scenario.language { app.launchArguments += ["--mobile-smoke-language", language] }
        if scenario.accessibilityTextSize {
            app.launchArguments += [
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
            ]
        }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        return app
    }

    private func openSettings(in app: XCUIApplication) {
        let identified = app.descendants(matching: .any)["mobile_tab_settings"]
        if identified.waitForExistence(timeout: 5), identified.isHittable {
            identified.tap()
        } else {
            let button = app.tabBars.buttons.element(boundBy: app.tabBars.buttons.count - 1)
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            button.tap()
        }
        XCTAssertTrue(app.descendants(matching: .any)["mobile_settings"].waitForExistence(timeout: 5))
    }

    /// Scrolls the lazily mounted Settings list until the element's whole frame is above the floating navigation.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, name: String) {
        let navigation = app.descendants(matching: .any)["mobile_tab_settings"]
        let window = app.windows.firstMatch.frame
        // Only a bottom bar floats over the list; a side or top navigation does not shorten the viewport.
        let floor = navigation.exists && navigation.frame.minY > window.midY ? navigation.frame.minY : window.maxY
        for _ in 0..<12 {
            if element.exists, !element.frame.isEmpty, element.frame.maxY <= floor { return }
            app.swipeUp()
        }
        XCTFail("\(name): the attribution cannot be scrolled clear of the navigation; frame=\(element.frame)")
    }
}
