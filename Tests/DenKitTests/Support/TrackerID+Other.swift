@testable import DenKit

extension TrackerID {
    /// A second tracker beside SIMKL, so fan-out, per-tracker delivery and union-read tests have two to tell apart.
    static let other = TrackerID(rawValue: "other")
}
