import Foundation
import Testing
@testable import Den

/// Moving focus along a poster row must not resolve a trailer for every card it passes. The device log showed
/// one den-reel `/prepare` per card at a 0.6–0.8 s step, because the trailer was started in its own `Task` the
/// moment the row's 400 ms debounce fired, where cancelling the row's task (focus moving on) could not reach it.
@MainActor
@Suite("A poster's trailer is resolved only when focus rests on it")
struct FocusRestTests {
    @MainActor
    private final class Calls {
        var trailers = 0
        var details = 0
    }

    private actor Sleeps {
        private(set) var requested: [Duration] = []
        func record(_ duration: Duration) { requested.append(duration) }
    }

    /// Focus moves on while the trailer is still waiting: the row cancels its task, as
    /// `FocusMemoryRowController` does on every focus change. The sleep never returns on its own, so only
    /// cancellation can end it.
    private func passThrough(_ calls: Calls) async {
        let warmup = Task { @MainActor in
            await FocusRest.warm(
                trailer: { calls.trailers += 1 },
                detail: {
                    calls.details += 1
                    withUnsafeCurrentTask { $0?.cancel() }   // focus left the card after the row's debounce
                },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) })
        }
        await warmup.value
    }

    @Test("focus passing through cards starts no trailer, but still prefetches each card's details")
    func test_passingThroughStartsNoTrailer() async {
        let calls = Calls()
        for _ in 0..<11 { await passThrough(calls) }
        #expect(calls.trailers == 0)
        #expect(calls.details == 11)
    }

    @Test("resting on a card starts its trailer exactly once, after the rest of the dwell")
    func test_restingStartsOneTrailer() async {
        let calls = Calls()
        let sleeps = Sleeps()
        await FocusRest.warm(trailer: { calls.trailers += 1 },
                             detail: { calls.details += 1 },
                             sleep: { await sleeps.record($0) })
        #expect(calls.trailers == 1)
        #expect(calls.details == 1)
        // The row has already waited `debounce`; the trailer waits for the remainder of the full dwell.
        #expect(await sleeps.requested == [FocusRest.trailerDwell - FocusRest.debounce])
        #expect(FocusRest.trailerDwell > .milliseconds(800), "longer than one card per press along a row")
    }

    @Test("with trailer autoplay off, resting on a card prefetches details and nothing else")
    func test_noTrailerWhenAutoplayOff() async {
        let calls = Calls()
        await FocusRest.warm(trailer: nil, detail: { calls.details += 1 }, sleep: { _ in })
        #expect(calls.trailers == 0)
        #expect(calls.details == 1)
    }
}
