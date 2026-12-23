import XCTest

// XCUI APIs are @MainActor as of Xcode 26.6 — the UI-test helpers run on the main actor.

/// tvOS focus helpers (TESTING §6): assert with `hasFocus` (carousel items "exist"
/// off-screen), and walk the focus engine directionally until a target is focused
/// or a wall is hit — never hardcode "press down N times".
@MainActor
extension XCUIApplication {
    /// The currently-focused element (tvOS).
    var focusedElement: XCUIElement {
        descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
    }

    // Return "" rather than throwing when nothing is focused — focus is briefly empty during view
    // transitions (e.g. genre chips swapping for posters), and a thrown query aborts the whole test.
    var focusedIdentifier: String { let e = focusedElement; return e.exists ? e.identifier : "" }
    var focusedLabel: String { let e = focusedElement; return e.exists ? e.label : "" }

    /// From a freshly opened Detail, walk focus down to the actions row and across to Sources.
    ///
    /// Sources stays disabled until the page's age-limit check lands, and a disabled button is a wall to a
    /// directional press: `Remote.press` sees focus stop on Watchlist and gives up within a few seconds. So wait
    /// for Sources to be enabled first — the condition the walk depends on — instead of racing the check.
    @discardableResult
    func reachSources() -> Bool {
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND isEnabled == true"), object: buttons["sources_button"])
        guard XCTWaiter().wait(for: [enabled], timeout: 20) == .completed else { return false }
        _ = Remote.press(.down, in: self) { focusedIdentifier.hasSuffix("_button") }
        return Remote.press(.right, in: self) { focusedIdentifier == "sources_button" }
            || Remote.press(.left, in: self) { focusedIdentifier == "sources_button" }
    }

    /// Reach the first category chip in the Search filter rail. Focus may start on a recommendation
    /// poster (right) or the search field — go left off the grid, down through the filters.
    @discardableResult
    func focusFirstCategory() -> Bool {
        for _ in 0..<16 {
            let id = focusedIdentifier
            if id.hasPrefix("genre_chip_") { return true }
            // From the poster grid or the full-area error/retry control the rail is to the LEFT; from the
            // search field / scope rows it's DOWN. The retry control can report the screen id (tab_search
            // shadows state_error when focused), so match it by its "Retry" label too.
            if id.hasPrefix("poster_") || id == "state_error" || focusedLabel.contains("Retry") {
                XCUIRemote.shared.press(.left)
            } else {
                XCUIRemote.shared.press(.down)
            }
            usleep(150_000)
        }
        return focusedIdentifier.hasPrefix("genre_chip_")
    }
}

@MainActor
enum Remote {
    /// Press a direction up to `max` times until `condition` holds. Detects a wall
    /// by comparing the focused element's identifier before/after a press.
    @discardableResult
    static func press(
        _ button: XCUIRemote.Button,
        in app: XCUIApplication,
        max: Int = 12,
        until condition: () -> Bool
    ) -> Bool {
        if condition() { return true }
        var lastFingerprint = ""
        for _ in 0..<max {
            let before = app.focusedIdentifier + "|" + app.focusedLabel
            XCUIRemote.shared.press(button)
            usleep(150_000)   // animations are disabled under --uitesting → focus settles fast
                              // (the loop re-checks the condition, so a rare slow settle just costs an extra iteration)
            if condition() { return true }
            let after = app.focusedIdentifier + "|" + app.focusedLabel
            if before == after && before == lastFingerprint { break }  // wall
            lastFingerprint = before
        }
        return condition()
    }

    /// Poll (WITHOUT pressing) up to `max` times for `condition` — e.g. focus restoring on its
    /// own after a navigation pop.
    @discardableResult
    static func waitFocus(in app: XCUIApplication, max: Int = 25, until condition: () -> Bool) -> Bool {
        for _ in 0..<max {
            if condition() { return true }
            usleep(120_000)
        }
        return condition()
    }
}
