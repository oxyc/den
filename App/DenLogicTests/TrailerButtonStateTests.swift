import DenKit
import Testing
@testable import Den

/// UX-04 / #917 — the detail page's Trailer button hides only when a title genuinely has no trailer, and stays
/// reachable as a Retry (never a disabled dead action) once discovery, delivery or the hand-off fails.
@Suite("TrailerButtonState (UX-04, #917)")
struct TrailerButtonStateTests {
    @Test("hidden up-front when the title has no trailer")
    func test_hiddenWhenUnavailable() {
        #expect(TrailerButtonState.isShown(noStreams: false, isSeries: false, state: .ready))
        #expect(!TrailerButtonState.isShown(noStreams: false, isSeries: false, state: .none))
    }

    @Test("dropped for a no-streams movie (the primary button already becomes Play Trailer)")
    func test_hiddenWhenNoStreamsMovie() {
        #expect(!TrailerButtonState.isShown(noStreams: true, isSeries: false, state: .ready))
        #expect(TrailerButtonState.isShown(noStreams: true, isSeries: true, state: .ready))
        #expect(!TrailerButtonState.isShown(noStreams: true, isSeries: true, state: .none))
    }

    @Test("every failure keeps the button, as a Retry")
    func test_failureStaysReachable() {
        for failure in [TrailerFailure.discovery, .delivery, .handoff] {
            let state = TrailerSurfaceState.failed(failure)
            #expect(TrailerButtonState.isShown(noStreams: false, isSeries: false, state: state), "\(failure)")
            #expect(TrailerButtonState.isRetry(state))
        }
        #expect(!TrailerButtonState.isRetry(.ready))
        #expect(!TrailerButtonState.isRetry(.none))
    }

    @Test("an unreachable discovery shows a retry, a genuine none shows nothing")
    func test_unreachableVersusNone() {
        func shown(_ resolved: ResolvedTrailer) -> Bool {
            let state = TrailerSurfaceState.classify(resolved: resolved, deliveryFailed: false, handoffFailed: false)
            return TrailerButtonState.isShown(noStreams: false, isSeries: false, state: state)
        }
        #expect(shown(.unreachable))
        #expect(!shown(.none))
    }
}
