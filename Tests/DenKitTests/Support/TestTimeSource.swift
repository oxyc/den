import Foundation
import Synchronization
@testable import DenKit

/// Advanceable `TimeSource` for deterministic TTL / backoff tests (TESTING §13).
/// No real sleeping — call `advance(by:)` to move the clock.
///
/// Its `sleep(for:)` stands in for `Task.sleep` in code that takes a sleep closure: a sleeper is suspended until
/// `advance(by:)` moves the clock to its deadline, so a test runs a 1 s timer or a 2 s backoff in no time, and a
/// timer that should not fire yet provably has not.
final class TestTimeSource: TimeSource, @unchecked Sendable {
    private struct Sleeper {
        let deadline: Date
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Date
        var nextID = 0
        var sleepers: [Int: Sleeper] = [:]
        var cancelled: Set<Int> = []
        var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state: Mutex<State>

    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        state = Mutex(State(now: start))
    }

    var now: Date { state.withLock { $0.now } }

    /// How many sleepers are waiting for the clock to move.
    var sleeping: Int { state.withLock { $0.sleepers.count } }

    /// Moves the clock, then wakes every sleeper whose deadline it reached.
    func advance(by interval: TimeInterval) {
        let due = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            state.now = state.now.addingTimeInterval(interval)
            let now = state.now
            let ready = state.sleepers.filter { $0.value.deadline <= now }
            for id in ready.keys { state.sleepers[id] = nil }
            return ready.sorted { $0.value.deadline < $1.value.deadline }.map(\.value.continuation)
        }
        for continuation in due { continuation.resume() }
    }

    func set(_ date: Date) {
        state.withLock { $0.now = date }
    }

    /// `Task.sleep(for:)` on this clock: returns once `advance(by:)` reaches `duration` from now; throws
    /// `CancellationError` if the sleeping task is cancelled first.
    @Sendable func sleep(for duration: Duration) async throws {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        guard seconds > 0 else { return try Task.checkCancellation() }
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let woken = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
                    if state.cancelled.remove(id) != nil { return nil }
                    state.sleepers[id] = Sleeper(deadline: state.now.addingTimeInterval(seconds),
                                                 continuation: continuation)
                    let count = state.sleepers.count
                    let ready = state.watchers.filter { $0.count <= count }.map(\.continuation)
                    state.watchers.removeAll { $0.count <= count }
                    return ready
                }
                guard let woken else { return continuation.resume(throwing: CancellationError()) }
                for watcher in woken { watcher.resume() }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                guard let sleeper = state.sleepers.removeValue(forKey: id) else {
                    state.cancelled.insert(id)
                    return nil
                }
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// This time source as a `Clock`, for code generic over one (`RequestPacer`).
    var clock: ManualClock { ManualClock(time: self, origin: now) }

    /// Returns once at least `count` sleepers wait on this clock: the code under test has reached its timer, so
    /// an `advance(by:)` now is seen by it.
    func untilSleeping(_ count: Int = 1) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = state.withLock { state -> Bool in
                if state.sleepers.count >= count { return true }
                state.watchers.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

/// A `Clock` read from a `TestTimeSource`: its instants are offsets from `origin`, and it sleeps on the source, so
/// `advance(by:)` moves it.
struct ManualClock: Clock {
    struct Instant: InstantProtocol {
        let offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    let time: TestTimeSource
    let origin: Date

    var now: Instant { Instant(offset: .seconds(time.now.timeIntervalSince(origin))) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try await time.sleep(for: now.duration(to: deadline))
    }
}
