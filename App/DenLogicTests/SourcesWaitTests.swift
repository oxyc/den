import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

/// The Sources screen's pending journey through its production path — `SourcesModel` over the app's
/// `StreamResolver` coalescer — with den-core deciding the phases. A manual clock stands in for time, so no test
/// sleeps and every threshold is crossed exactly.
@MainActor
@Suite("Sources screen — waiting and recovery")
struct SourcesWaitTests {
    /// Sleeps that return only when the test moves time past them.
    final class ManualClock: @unchecked Sendable {
        private struct Sleeper { let deadline: Double; let continuation: CheckedContinuation<Void, any Error> }
        private struct State {
            var now = 0.0
            var next = 0
            var sleepers: [Int: Sleeper] = [:]
            var cancelled: Set<Int> = []
        }
        private let state = Mutex(State())

        var sleeping: Int { state.withLock { $0.sleepers.count } }

        @Sendable func sleep(_ duration: Duration) async throws {
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            let id = state.withLock { state -> Int in state.next += 1; return state.next }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let cancelled = state.withLock { state -> Bool in
                        if state.cancelled.remove(id) != nil { return true }
                        state.sleepers[id] = Sleeper(deadline: state.now + seconds, continuation: continuation)
                        return false
                    }
                    if cancelled { continuation.resume(throwing: CancellationError()) }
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

        func advance(by seconds: Double) {
            let due = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
                state.now += seconds
                let now = state.now
                let ready = state.sleepers.filter { $0.value.deadline <= now }
                for id in ready.keys { state.sleepers[id] = nil }
                return ready.map(\.value.continuation)
            }
            for continuation in due { continuation.resume() }
        }
    }

    /// A source provider whose every lookup waits until the test answers it, and says whether it was cancelled.
    final class HeldSources: SourcesProviding, @unchecked Sendable {
        private struct Held { let id: UUID; let continuation: CheckedContinuation<SourcesResolution, Never> }
        private struct State {
            var asked = 0
            var cancelled = 0
            var held: [Held] = []
            var cancelledEarly: Set<UUID> = []
        }
        private let state = Mutex(State())

        var asked: Int { state.withLock { $0.asked } }
        var cancelled: Int { state.withLock { $0.cancelled } }
        var holding: Int { state.withLock { $0.held.count } }

        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
            let slot = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let early = state.withLock { state -> Bool in
                        state.asked += 1
                        if state.cancelledEarly.remove(slot) != nil { return true }
                        state.held.append(Held(id: slot, continuation: continuation))
                        return false
                    }
                    if early { continuation.resume(returning: .unreachable) }
                }
            } onCancel: {
                // The test may already have answered this lookup; then there is nothing to cancel.
                let held = state.withLock { state -> Held? in
                    guard let index = state.held.firstIndex(where: { $0.id == slot }) else {
                        state.cancelledEarly.insert(slot)
                        return nil
                    }
                    state.cancelled += 1
                    return state.held.remove(at: index)
                }
                held?.continuation.resume(returning: .unreachable)
            }
        }

        /// Answer the oldest lookup still held.
        func answer(_ resolution: SourcesResolution) {
            state.withLock { state -> Held? in state.held.isEmpty ? nil : state.held.removeFirst() }?
                .continuation.resume(returning: resolution)
        }
    }

    final class Done: @unchecked Sendable {
        private let state = Mutex(false)
        var isDone: Bool { state.withLock { $0 } }
        func mark() { state.withLock { $0 = true } }
    }

    private let id = MediaIdentifier(1, .movie)
    private let rows = [RankedStream(stream: AddonStream(id: "s", url: URL(string: "https://x/a.mkv")!, title: "A",
                                                         behaviorHints: .none),
                                     metadata: StreamMetadata())]

    private func model(_ held: HeldSources, _ clock: ManualClock, jitter: Double = 0) -> SourcesModel {
        // No reuse window: every load here is a lookup the test answers, not the coalescer's cached copy.
        SourcesModel(id: id, provider: StreamResolver(inner: held, ttl: 0),
                     timer: SourceWaitTimer(sleep: clock.sleep, jitter: { jitter }))
    }

    /// Yield until `condition` holds; the work under test runs on other tasks and the main actor.
    private func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        var tries = 0
        while !condition(), tries < 1_000_000 {
            tries += 1
            await Task.yield()
        }
        #expect(condition(), sourceLocation: sourceLocation)
    }

    @Test("a held lookup turns slow at 5 s, keeps its spinner, and lands its answer")
    func test_slowThenAnswered() async {
        let held = HeldSources(), clock = ManualClock()
        let model = model(held, clock)
        let load = Task { await model.load() }
        await until { held.holding == 1 && clock.sleeping == 1 }
        #expect(model.wait == .loading)
        clock.advance(by: 4.999)
        #expect(model.wait == .loading)
        clock.advance(by: 0.001)
        await until { model.wait == .slow }
        if case .loading = model.state {} else { Issue.record("still loading while slow") }
        held.answer(.streams(rows))
        await load.value
        #expect(model.state.loadedValue == rows)
        #expect(model.wait == nil)
        #expect(held.asked == 1, "one fan-out")
    }

    @Test("at 20 s the lookup is aborted and Retry runs exactly one new fan-out")
    func test_deadlineThenRetry() async {
        let held = HeldSources(), clock = ManualClock()
        let model = model(held, clock)
        let load = Task { await model.load() }
        await until { held.holding == 1 && clock.sleeping == 1 }
        clock.advance(by: 5)
        await until { model.wait == .slow && clock.sleeping == 1 }
        clock.advance(by: 15)
        await load.value
        // The request behind the wait was cancelled, not just ignored.
        await until { held.cancelled == 1 }
        guard case .failed(let message) = model.state else { Issue.record("expected the deadline failure"); return }
        #expect(message == SourcesModel.deadlineMessage)
        let retry = Task { await model.load() }
        await until { held.holding == 1 }
        #expect(held.asked == 2, "one fan-out per attempt")
        held.answer(.streams(rows))
        await retry.value
        #expect(model.state.loadedValue == rows)
    }

    @Test("Retry while a lookup is held cancels it, and its late answer never lands")
    func test_retryFencesTheOldLookup() async {
        let held = HeldSources(), clock = ManualClock()
        let model = model(held, clock)
        let first = Task { await model.load() }
        await until { held.holding == 1 }
        let retry = Task { await model.load() }
        await first.value
        await until { held.asked == 2 }
        // The superseded fan-out was aborted.
        await until { held.cancelled == 1 }
        held.answer(.streams(rows))
        await retry.value
        #expect(model.state.loadedValue == rows)
        held.answer(.noSources)   // nothing left to answer; a stray late answer is a no-op
        #expect(model.state.loadedValue == rows)
    }

    @Test("reconnecting runs one jittered retry; a second reconnection after it runs none")
    func test_connectivityRetriesOnce() async {
        let held = HeldSources(), clock = ManualClock()
        let model = model(held, clock, jitter: 0.25)
        let load = Task { await model.load() }
        await until { held.holding == 1 }
        held.answer(.unreachable)
        await load.value
        #expect(model.state.isFailure)
        #expect(clock.sleeping == 0, "the answered lookup's timer is gone, so the one sleeping next is the retry")
        model.connectivityRestored()
        model.connectivityRestored()   // a flapping signal schedules nothing more
        await until { clock.sleeping == 1 }
        clock.advance(by: 0.999)   // 500 ms + 0.25 × 2 s
        #expect(held.asked == 1, "not before den-core's delay")
        clock.advance(by: 0.001)
        await until { held.holding == 1 }
        #expect(held.asked == 2)
        held.answer(.unreachable)
        await until { model.wait == nil && model.state.isFailure }
        model.connectivityRestored()
        for _ in 0..<100 { await Task.yield() }
        #expect(clock.sleeping == 0 && held.asked == 2, "one automatic retry per lookup")
    }

    @Test("a failed refresh keeps the rows on screen and says why; a confirmed empty clears them")
    func test_retainedRows() async {
        let held = HeldSources(), clock = ManualClock()
        let model = model(held, clock)
        let first = Task { await model.load() }
        await until { held.holding == 1 }
        held.answer(.streams(rows, caveat: StreamListCaveat(staleSince: nil, unansweredSources: 1)))
        await first.value
        let refresh = Task { await model.load() }
        await until { held.holding == 1 }
        #expect(model.state.loadedValue == rows, "the rows stay while they are refreshed")
        held.answer(.sourcesUnanswered)
        await refresh.value
        #expect(model.state.loadedValue == rows)
        #expect(model.caveat.unansweredSources == 1, "with the caveat they were shown with")
        #expect(model.refreshFailure != nil)
        let again = Task { await model.load() }
        await until { held.holding == 1 }
        held.answer(.noSources)
        await again.value
        if case .empty = model.state {} else { Issue.record("a confirmed empty clears the list") }
        #expect(model.refreshFailure == nil)
    }

    @Test("leaving the screen or changing its authority cancels the lookup, and nothing publishes after")
    func test_cancellation() async {
        let held = HeldSources(), clock = ManualClock()
        let model = model(held, clock)
        let load = Task { await model.load() }
        await until { held.holding == 1 }
        model.cancel()
        load.cancel()
        await load.value
        await until { held.cancelled == 1 }
        #expect(model.wait == nil)
        if case .loading = model.state {} else { Issue.record("a cancelled lookup must not publish") }
        model.connectivityRestored()
        for _ in 0..<100 { await Task.yield() }
        #expect(held.asked == 1, "a cancelled screen gets no automatic retry")
    }

    @Test("a creator that stops waiting leaves the shared fan-out's answer cached for the caller still on it")
    func test_abandonedCreatorStillCaches() async {
        let held = HeldSources()
        let resolver = StreamResolver(inner: held)
        let creator = Task { await resolver.resolveSources(for: id) }
        await until { held.holding == 1 }
        let poster = Task { await resolver.resolveSources(for: id) }
        var tries = 0
        while await resolver.waiting(for: id) < 2, tries < 1_000_000 {
            tries += 1
            await Task.yield()
        }
        #expect(await resolver.waiting(for: id) == 2, "the poster joined the creator's fan-out")
        creator.cancel()
        guard case .cancelled = await creator.value else { Issue.record("the creator answers at once"); return }
        #expect(held.cancelled == 0, "the poster still wants it, so the fan-out runs on")
        held.answer(.streams(rows))
        #expect(await poster.value.playable == rows)
        // The answer the poster got is the title's: a third ask is served from it, not by a new fan-out.
        let third = Task { await resolver.resolveSources(for: id) }
        let done = Done()
        Task { _ = await third.value; done.mark() }
        await until { done.isDone || held.asked > 1 }
        #expect(held.asked == 1, "no duplicate fan-out")
        if held.asked > 1 { held.answer(.noSources) }   // release a duplicate so a failure can't hang the run
        #expect(await third.value.playable == rows)
    }
}
