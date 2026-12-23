import Foundation

/// Admission for backend health reads. The session drives this from its existing state monitor and may force the
/// first-frame/end boundaries; progress ticks never consult it.
struct MobilePlaybackHealthCadence {
    static let interval: Duration = .seconds(2)
    private var next: ContinuousClock.Instant?

    mutating func claim(at now: ContinuousClock.Instant, force: Bool) -> Bool {
        guard force || next.map({ now >= $0 }) ?? true else { return false }
        next = now.advanced(by: Self.interval)
        return true
    }
}
