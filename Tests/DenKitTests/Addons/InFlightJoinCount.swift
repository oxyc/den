import Synchronization

/// Callers that joined an in-flight availability check, from `TitleAvailability`'s `observeInFlightJoin`. A test
/// waits on this rather than on a fixed number of yields, which a loaded machine can run before the joining task
/// has even started.
final class InFlightJoinCount: @unchecked Sendable {
    private let value = Mutex(0)
    func add() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}
