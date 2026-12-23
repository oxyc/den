import DenKit
import Foundation
import Testing
@testable import Den

/// The "Still watching?" check: a series left running after the TV switched input played on into an empty
/// room, because tvOS reports no input switch. The router counts unattended auto-advances and holds the next
/// episode once the run is long enough.
@MainActor
@Suite("Still watching?")
struct StillWatchingTests {
    private let series = MediaIdentifier(65495, .tv)

    private func episode(_ number: Int, auto: Bool = true) -> PlayRoute {
        PlayRoute(candidates: [URL(string: "https://a/\(number)")!], mediaID: series, seasonNumber: 1,
                  episodeNumber: number, isAutoAdvance: auto)
    }

    /// One natural end the way the player drives it: an advance is queued only when no prompt is needed,
    /// then the closing cover presents it. Returns whether the next episode was held instead.
    private func naturalEnd(_ router: Router, into next: PlayRoute) -> Bool {
        let current = router.playRoute
        if router.needsStillWatchingCheck {
            router.askStillWatching(next)
            return true
        }
        router.queueAutoAdvance(next)
        router.playRoute = nil
        if let current { router.playerClosed(current.id) } else { router.advanceIfPending() }
        return false
    }

    @Test("two unattended auto-advances play; the third automatic start asks first")
    func test_promptsOnTheThirdUnattendedStart() {
        let router = Router()
        router.play(episode(1, auto: false))
        #expect(!naturalEnd(router, into: episode(2)), "E1 → E2 starts on its own")
        #expect(!naturalEnd(router, into: episode(3)), "E2 → E3 starts on its own")
        #expect(router.consecutiveAutoAdvances == 2)
        #expect(naturalEnd(router, into: episode(4)), "E3 → E4 asks")
        #expect(router.stillWatchingNext?.episodeNumber == 4)
        #expect(router.playRoute?.episodeNumber == 3, "the finished episode's player stays up under the prompt")
    }

    @Test("any remote press starts the count over")
    func test_pressResets() {
        let router = Router()
        router.play(episode(1, auto: false))
        _ = naturalEnd(router, into: episode(2))
        _ = naturalEnd(router, into: episode(3))
        router.noteRemoteInput()   // a press during E3
        #expect(router.consecutiveAutoAdvances == 0)
        #expect(!naturalEnd(router, into: episode(4)), "someone is there: E4 starts on its own")
        #expect(!naturalEnd(router, into: episode(5)))
        #expect(naturalEnd(router, into: episode(6)), "two unattended starts after the press, then it asks")
    }

    @Test("a manual play starts the count over, and so does a deliberate Next Episode")
    func test_manualPlayResets() {
        let router = Router()
        router.play(episode(1, auto: false))
        _ = naturalEnd(router, into: episode(2))
        _ = naturalEnd(router, into: episode(3))
        #expect(router.needsStillWatchingCheck)

        router.play(episode(7, auto: false))
        router.advanceIfPending()
        #expect(router.consecutiveAutoAdvances == 0 && !router.needsStillWatchingCheck)

        _ = naturalEnd(router, into: episode(8))
        _ = naturalEnd(router, into: episode(9))
        #expect(router.needsStillWatchingCheck)
        // The transport's Next Episode queues a deliberate route straight away (`playNextEpisode`).
        let current = router.playRoute!
        router.queueAutoAdvance(episode(10, auto: false))
        router.playRoute = nil
        router.playerClosed(current.id)
        #expect(router.playRoute?.episodeNumber == 10)
        #expect(router.consecutiveAutoAdvances == 0 && !router.needsStillWatchingCheck)
    }

    @Test("Continue starts the held episode as a fresh play")
    func test_continueStartsHeldEpisode() {
        let router = Router()
        router.play(episode(1, auto: false))
        _ = naturalEnd(router, into: episode(2))
        _ = naturalEnd(router, into: episode(3))
        let current = router.playRoute!
        #expect(naturalEnd(router, into: episode(4)))

        router.continueWatching()
        router.playRoute = nil
        router.playerClosed(current.id)

        #expect(router.playRoute?.episodeNumber == 4)
        #expect(router.stillWatchingNext == nil && router.consecutiveAutoAdvances == 0)
    }

    @Test("no answer stops: the held episode never starts, even when the player later closes")
    func test_noAnswerNeverStartsNextEpisode() {
        let router = Router()
        router.play(episode(1, auto: false))
        _ = naturalEnd(router, into: episode(2))
        _ = naturalEnd(router, into: episode(3))
        let current = router.playRoute!
        #expect(naturalEnd(router, into: episode(4)))

        router.stopWatching(answered: false)   // the 60 s timeout
        #expect(router.stillWatchingNext == nil)
        #expect(router.playRoute?.id == current.id, "the finished player stays where it ended")

        router.playRoute = nil                 // the viewer comes back and presses Menu
        router.playerClosed(current.id)
        #expect(router.playRoute == nil, "nothing was queued behind the prompt")
    }

    @Test("a player that closes with the prompt up does not start the held episode")
    func test_closingWithPromptDropsIt() {
        let router = Router()
        router.play(episode(1, auto: false))
        _ = naturalEnd(router, into: episode(2))
        _ = naturalEnd(router, into: episode(3))
        let current = router.playRoute!
        #expect(naturalEnd(router, into: episode(4)))

        router.playRoute = nil
        router.playerClosed(current.id)

        #expect(router.stillWatchingNext == nil && router.playRoute == nil)
    }
}
