import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Concurrency alone does not bound a request RATE — six fast cache-miss requests are still a spike, and
/// that spike is what trips TMDB's throttling on a launch or browse burst. The pacer is the thing that
/// stops it, and it had no tests.
///
/// The pacer runs on a `ManualClock`: each test reads which callers are waiting and moves the clock, so the spacing is
/// checked exactly instead of against a wall-clock margin.
@Suite("RequestPacer", .timeLimit(.minutes(1)))
struct RequestPacerTests {
    /// An interval a `Double` holds exactly, so the clock lands on each start without rounding.
    private let interval: Duration = .milliseconds(250)

    /// Callers started on `pacer`, counted as they get their slot.
    private final class Callers: Sendable {
        private let done = Mutex(0)
        var started: Int { done.withLock { $0 } }

        func start(_ count: Int, on pacer: RequestPacer<ManualClock>) async throws {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<count {
                    group.addTask {
                        try await pacer.pace()
                        self.done.withLock { $0 += 1 }
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    /// Yields until every one of `total` callers has either started or is waiting on `time` — no real time passes.
    private func settled(_ callers: Callers, of total: Int, on time: TestTimeSource) async {
        while callers.started + time.sleeping < total { await Task.yield() }
    }

    @Test("starts are spaced by the interval, even when everything asks at once")
    func test_pacesConcurrentCallers() async throws {
        let time = TestTimeSource()
        let pacer = RequestPacer(minInterval: interval, clock: time.clock)
        let callers = Callers()
        async let starts: Void = callers.start(10, on: pacer)
        await settled(callers, of: 10, on: time)
        #expect(callers.started == 1, "one starts at once; the other nine wait their turn")

        time.advance(by: 2)   // eight intervals
        await settled(callers, of: 10, on: time)
        #expect(callers.started == 9 && time.sleeping == 1, "one start per interval, no sooner")

        time.advance(by: 0.25)
        await settled(callers, of: 10, on: time)
        #expect(callers.started == 10)
        try await starts
    }

    /// A caller arriving after the gap has already elapsed must not be made to wait again — pacing is a
    /// floor on the interval, not a tax on every request.
    @Test("a late caller starts immediately")
    func test_noWaitWhenTheGapHasPassed() async throws {
        let time = TestTimeSource()
        let pacer = RequestPacer(minInterval: interval, clock: time.clock)
        try await pacer.pace()
        time.advance(by: 1)

        let callers = Callers()
        async let starts: Void = callers.start(1, on: pacer)
        await settled(callers, of: 1, on: time)
        #expect(callers.started == 1, "an idle pacer must not delay anyone")
        try await starts
    }

    @Test("a zero interval paces nothing")
    func test_zeroInterval() async throws {
        let time = TestTimeSource()
        let pacer = RequestPacer(minInterval: .zero, clock: time.clock)
        let callers = Callers()
        async let starts: Void = callers.start(20, on: pacer)
        await settled(callers, of: 20, on: time)
        #expect(callers.started == 20 && time.sleeping == 0)
        try await starts
    }

    /// Cancelled requests must not charge their reserved slots to the request that comes next.
    ///
    /// The reservation is made before the sleep, so an abandoned request left a permanent gap in the
    /// schedule. On tvOS a focus change cancels continuously, and the debt was unbounded — it accumulated
    /// across every cancelled probe and then landed, in full, on the viewer pressing Play.
    @Test("an abandoned request gives its slot back instead of charging the next one")
    func test_cancelledRequestsDoNotChargeTheNextCaller() async throws {
        let time = TestTimeSource()
        let pacer = RequestPacer(minInterval: interval, clock: time.clock)
        // 50 requests that all give up immediately. Un-refunded that reserves 50 intervals of schedule.
        for _ in 0..<50 {
            let task = Task { try await pacer.pace() }
            task.cancel()
            _ = try? await task.value
        }
        let callers = Callers()
        async let starts: Void = callers.start(1, on: pacer)
        await settled(callers, of: 1, on: time)
        // The first of the fifty took its slot without waiting, so it was never abandoned: one interval is owed.
        time.advance(by: 0.25)
        await settled(callers, of: 1, on: time)
        #expect(callers.started == 1, "the next real request waited for slots nobody used")
        try await starts
    }
}
