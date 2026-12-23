@testable import Den
import DenKit
import XCTest

final class MobileSharePlayTests: XCTestCase {
    @MainActor
    func testSharePlayActivationBoundaryPreservesEveryTypedOutcome() async {
        let activity = DenWatchActivity(identifier: MediaIdentifier(550, .movie), title: "Example")
        let outcomes: [SharePlayActivationOutcome] = [.started, .cancelled, .unavailable, .failed]
        for expected in outcomes {
            let center = DenSharePlayCenter(activation: { _ in expected })
            let outcome = await center.activate(activity)
            XCTAssertEqual(outcome, expected)
        }
    }
}
