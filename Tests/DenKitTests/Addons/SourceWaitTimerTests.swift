import Foundation
import Synchronization
import Testing
@testable import DenKit

/// den-core's wait policy as the apps run it: the phases a held lookup moves through, the deadline that aborts it,
/// and the one automatic retry. On a manual clock, so no test sleeps.
@Suite("Source lookup wait")
struct SourceWaitTimerTests {
    /// A lookup that answers only when told to, and says whether it was cancelled instead.
    final class HeldLookup: @unchecked Sendable {
        private struct State {
            var answer: CheckedContinuation<String?, Never>?
            var cancelled = false
            var started = 0
        }
        private let state = Mutex(State())

        var cancelled: Bool { state.withLock { $0.cancelled } }
        var started: Int { state.withLock { $0.started } }

        func run() async -> String? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let cancelled = state.withLock { state -> Bool in
                        state.started += 1
                        if state.cancelled { return true }
                        state.answer = continuation
                        return false
                    }
                    if cancelled { continuation.resume(returning: nil) }
                }
            } onCancel: {
                let held = state.withLock { state -> CheckedContinuation<String?, Never>? in
                    state.cancelled = true
                    defer { state.answer = nil }
                    return state.answer
                }
                held?.resume(returning: nil)
            }
        }

        func answer(_ value: String) {
            state.withLock { state -> CheckedContinuation<String?, Never>? in
                defer { state.answer = nil }
                return state.answer
            }?.resume(returning: value)
        }
    }

    @MainActor final class Phases {
        var seen: [SourceWaitPhase] = []
    }

    @Test("a held lookup says it is taking longer at 5 s, and still lands its answer")
    @MainActor func test_slowThenAnswered() async throws {
        let clock = TestTimeSource()
        let timer = SourceWaitTimer(sleep: clock.sleep, jitter: { 0.5 })
        let lookup = HeldLookup()
        let phases = Phases()
        let run = Task {
            await timer.run(attempt: 0, onPhase: { phases.seen.append($0) }, lookup: { await lookup.run() })
        }
        await clock.untilSleeping()
        #expect(phases.seen == [.loading])
        clock.advance(by: 4.999)
        #expect(phases.seen == [.loading], "nothing changes before the threshold")
        clock.advance(by: 0.001)
        await clock.untilSleeping()
        #expect(phases.seen == [.loading, .slow])
        lookup.answer("releases")
        guard case .answered(let value) = await run.value else { Issue.record("expected an answer"); return }
        #expect(value == "releases")
        #expect(phases.seen == [.loading, .slow], "the slow notice is published once, never ticked")
        #expect(clock.sleeping == 0, "no timer of the lookup outlives its answer")
        #expect(lookup.started == 1, "one fan-out")
    }

    @Test("at 20 s the lookup is cancelled, not just ignored")
    @MainActor func test_deadlineAbortsTheLookup() async {
        let clock = TestTimeSource()
        let timer = SourceWaitTimer(sleep: clock.sleep, jitter: { 0.5 })
        let lookup = HeldLookup()
        let phases = Phases()
        let run = Task {
            await timer.run(attempt: 0, onPhase: { phases.seen.append($0) }, lookup: { await lookup.run() })
        }
        await clock.untilSleeping()
        clock.advance(by: 5)
        await clock.untilSleeping()
        clock.advance(by: 15)
        guard case .deadline = await run.value else { Issue.record("expected the deadline"); return }
        #expect(phases.seen == [.loading, .slow, .deadline])
        #expect(lookup.cancelled, "the request behind the wait is aborted")
    }

    @Test("an answer before the threshold never shows the slow notice")
    @MainActor func test_fastAnswer() async {
        let clock = TestTimeSource()
        let timer = SourceWaitTimer(sleep: clock.sleep, jitter: { 0.5 })
        let phases = Phases()
        guard case .answered(let value) = await timer.run(attempt: 0, onPhase: { phases.seen.append($0) },
                                                          lookup: { "now" })
        else { Issue.record("expected an answer"); return }
        #expect(value == "now")
        #expect(!phases.seen.contains(.slow))
    }

    @Test("cancelling the caller cancels the lookup")
    @MainActor func test_callerCancellation() async {
        let clock = TestTimeSource()
        let timer = SourceWaitTimer(sleep: clock.sleep, jitter: { 0.5 })
        let lookup = HeldLookup()
        let run = Task { await timer.run(attempt: 0, onPhase: { _ in }, lookup: { await lookup.run() }) }
        await clock.untilSleeping()
        run.cancel()
        _ = await run.value
        #expect(lookup.cancelled)
        #expect(clock.sleeping == 0, "no timer is left behind")
    }

    @Test("connectivity returning allows one jittered retry per lookup")
    func test_automaticRetry() {
        let timer = SourceWaitTimer(sleep: { _ in }, jitter: { 0.42 })
        #expect(timer.automaticRetryDelay(attempt: 0) == .milliseconds(500 + 840))
        #expect(timer.automaticRetryDelay(attempt: 1) == nil, "the retry has run; Retry is the viewer's after that")
        let spread = (0..<5).map { Double($0) / 5 }.map { jitter in
            SourceWaitTimer(sleep: { _ in }, jitter: { jitter }).automaticRetryDelay(attempt: 0)!
        }
        #expect(spread.allSatisfy { $0 >= .milliseconds(500) && $0 < .milliseconds(2_500) })
        #expect(Set(spread).count == spread.count, "devices coming back together don't ask at once")
    }
}
