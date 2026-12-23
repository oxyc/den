import DenKit
import Foundation
import Testing
@testable import Den

extension RouterTests {
    @Test("hard update retires active, queued, blocked and still-watching playback; allowed commands recover")
    func hardUpdateRetiresAllPlaybackAdmission() async {
        let router = Router()
        let first = PlayRoute(candidates: [URL(string: "https://a/1")!])
        let next = PlayRoute(candidates: [URL(string: "https://a/2")!])
        router.play(first)
        router.play(next) // pending manual behind the first cover
        router.queueAutoAdvance(next)
        router.askStillWatching(next)
        var opened = false
        router.holdBlockedOpen(MediaIdentifier(1, .movie)) { opened = true }
        router.setHardUpdateRequired(true)
        #expect(router.playRoute == nil && router.blockedOpen == nil && router.stillWatchingNext == nil)
        #expect(!router.handle(URL(string: "den://play/mp4")!))
        #expect(!router.handle(URL(string: "den://media/movie/1")!))
        router.resumeBlockedOpen()
        router.resumeBlockedPlay()
        router.continueWatching()
        router.playerClosed(first.id)
        #expect(router.playRoute == nil && !opened)
        router.setHardUpdateRequired(false)
        router.advanceIfPending()
        #expect(router.playRoute == nil, "allowing current commands must not revive old queued work")
        router.play(next)
        #expect(router.playRoute?.id == next.id)
    }

    @Test("hard activation during a parental await retires its answer even after recovery")
    func hardUpdateDuringParentalAwait() async {
        let router = Router()
        let gate = HeldGate<Void>()
        router.parentalGate = { _ in await gate.hold(); return true }
        router.play(PlayRoute(candidates: [URL(string: "https://a/1")!], mediaID: MediaIdentifier(1, .movie)))
        let pending = router.gateCheck
        await gate.arrival()
        router.setHardUpdateRequired(true)
        router.setHardUpdateRequired(false)
        gate.release(())
        await pending?.value
        #expect(router.blockedPlay == nil && router.playRoute == nil)
    }

}
