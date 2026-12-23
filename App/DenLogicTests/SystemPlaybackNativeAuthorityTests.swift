import Foundation
import Testing
@testable import Den

extension SystemPlaybackOwnershipTests {
    @Test("tvOS native delegate outcomes stay ordered and fenced to the exact player generation")
    func nativePictureInPictureAuthority() throws {
        let firstPlayer = NSObject()
        let secondPlayer = NSObject()
        var authority = DenNativePictureInPictureAuthority()

        _ = authority.replacePlayer(firstPlayer)
        let first = authority.willStart(player: firstPlayer)
        #expect(first != nil)
        let firstDidStart = authority.didStart()
        #expect(firstDidStart)
        let firstDidStop = authority.didStop()
        #expect(firstDidStop)
        #expect(authority.failure == nil, "normal native stop must not become a start failure")

        let staleAttempt = authority.willStart(player: firstPlayer)
        let stale = try #require(staleAttempt)
        _ = authority.replacePlayer(secondPlayer)
        let currentAttempt = authority.willStart(player: secondPlayer)
        let current = try #require(currentAttempt)
        let retiredFailure = authority.failedToStart()
        #expect(retiredFailure == nil,
                "the retired player's ordered late callback must not claim the replacement")
        let failure = authority.failedToStart()
        #expect(failure == current)
        #expect(authority.failure == current)
        #expect(stale != current)
        let consumedStale = authority.consumeFailure(stale)
        #expect(!consumedStale)
        let consumedCurrent = authority.consumeFailure(current)
        #expect(consumedCurrent)
        #expect(authority.failure == nil, "Retry or Dismiss consumes only the exact receipt once")
        let retriedAttempt = authority.willStart(player: secondPlayer)
        let retried = try #require(retriedAttempt)
        #expect(retried != current, "Retry receives a new attempt receipt on the same player generation")
        let retriedFailure = authority.failedToStart()
        #expect(retriedFailure == retried)
        let consumedRetry = authority.consumeFailure(retried)
        #expect(consumedRetry)

        var stopped = DenNativePictureInPictureAuthority()
        _ = stopped.replacePlayer(firstPlayer)
        _ = stopped.willStart(player: firstPlayer)
        _ = stopped.replacePlayer(secondPlayer)
        _ = stopped.willStart(player: secondPlayer)
        let retiredDidStart = stopped.didStart()
        #expect(!retiredDidStart, "a late didStart stays assigned to the retired generation")
        let currentDidStart = stopped.didStart()
        #expect(currentDidStart)
        let retiredDidStop = stopped.didStop()
        #expect(!retiredDidStop, "the retired generation's didStop cannot clear current PiP")
        let currentDidStop = stopped.didStop()
        #expect(currentDidStop, "the current generation's didStop relinquishes current PiP")
    }

    @Test("tvOS PiP failure notices remain pending off-window and exact actions consume them")
    func durablePictureInPictureFailureNotice() throws {
        let player = NSObject()
        var native = DenNativePictureInPictureAuthority()
        _ = native.replacePlayer(player)
        let pendingReceipt = native.willStart(player: player)
        let receipt = try #require(pendingReceipt)
        let authority = DenPiPFailureNoticeAuthority.native(receipt)
        var notice = DenPiPFailureNoticeState()

        notice.publish(authority)
        let detachedPresentation = notice.nextPresentation(isAttached: false)
        #expect(detachedPresentation == nil)
        #expect(notice.pending == authority, "off-window publication must remain durable")
        let attachedPresentation = notice.nextPresentation(isAttached: true)
        #expect(attachedPresentation == authority)
        let duplicatePresentation = notice.nextPresentation(isAttached: true)
        #expect(duplicatePresentation == nil,
                "an attached render must not duplicate the same alert")
        let consumedVisible = notice.consume(authority)
        #expect(consumedVisible, "Retry or Dismiss accepts the exact visible authority")
        #expect(notice.pending == nil)
        let consumedStale = notice.consume(authority)
        #expect(!consumedStale, "a stale alert action cannot run twice")

        notice.publish(authority)
        let repeatedPresentation = notice.nextPresentation(isAttached: true)
        #expect(repeatedPresentation == authority)
        let dismissed = notice.consume(authority)
        #expect(dismissed, "Dismiss uses the same exact-authority fence as Retry")
        #expect(notice.pending == nil)
    }

    @Test("the audio-only notice follows the software route and exact mirror publication")
    func truthfulAirPlayPresentation() {
        let softwareAudioOnly = DenSystemPlaybackPresentation(
            route: .software, airPlayPictureStaysLocal: true, screenMirrored: false
        )
        #expect(softwareAudioOnly.showsAudioOnlyAirPlayNotice)

        let mirrored = DenSystemPlaybackPresentation(
            route: .software, airPlayPictureStaysLocal: true, screenMirrored: true
        )
        #expect(!mirrored.showsAudioOnlyAirPlayNotice)

        let nativeVideo = DenSystemPlaybackPresentation(
            route: .native, airPlayPictureStaysLocal: true, screenMirrored: false
        )
        #expect(!nativeVideo.showsAudioOnlyAirPlayNotice)

        let audioOnlyOrUnknown = DenSystemPlaybackPresentation(
            route: .software, airPlayPictureStaysLocal: false, screenMirrored: false
        )
        #expect(!audioOnlyOrUnknown.showsAudioOnlyAirPlayNotice)
    }
}
