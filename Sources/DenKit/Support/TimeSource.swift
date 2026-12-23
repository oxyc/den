import Foundation

/// Injected "now" (TESTING §13: no real `Date()` in logic). Caches, rate-limiters,
/// and backoff read time through this seam so tests can advance it deterministically
/// without `Task.sleep`.
public protocol TimeSource: Sendable {
    var now: Date { get }
}

/// Production clock — the wall clock.
public struct SystemTimeSource: TimeSource {
    public init() {}
    public var now: Date { Date() }
}
