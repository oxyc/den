import DenKit
import Foundation

/// Show/enable logic for the detail page's separate **Trailer** action button, pulled out of the
/// SwiftUI view so it's unit-testable (the view just reads these).
enum TrailerButtonState {
    /// Whether the separate Trailer button is shown at all.
    /// - Hidden when the title has **no trailer** (`state == .none`) — resolved up-front, before any tap.
    /// - Hidden when a non-series title has **no streams**: the *primary* button already becomes
    ///   "Play Trailer" in that case, so a second Trailer button would be redundant.
    /// A *failed* trailer keeps the button, as a Retry: a delivery problem is not "no trailer".
    static func isShown(noStreams: Bool, isSeries: Bool, state: TrailerSurfaceState) -> Bool {
        (!noStreams || isSeries) && state != .none
    }

    /// The button is never disabled: after a failure it is the Retry, so tvOS focus stays on a live action.
    static func isRetry(_ state: TrailerSurfaceState) -> Bool {
        if case .failed = state { return true }
        return false
    }
}
