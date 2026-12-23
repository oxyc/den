@testable import Den
import DenKit
import Foundation
import Testing

/// #917 — the iPhone/iPad detail trailer tells "no trailer" from "a trailer that could not be delivered".
@MainActor
@Suite("Mobile detail trailer state (#917)")
struct MobileDetailTrailerStateTests {
    private let inline = ResolvedTrailer.inline([URL(string: "https://reel.example/a.mp4")!])

    @Test("a genuine none shows nothing, an unreachable discovery shows a retry")
    func noneVersusUnreachable() {
        let playback = MobileDetailTrailerPlayback()
        playback.accept(.none, identity: "a", ambientAllowed: false)
        #expect(playback.state == .none)
        playback.accept(.unreachable, identity: "a", ambientAllowed: false)
        #expect(playback.state == .failed(.discovery))
    }

    @Test("candidates exhausted with no YouTube floor is a delivery failure, not none")
    func deliveryFailureWithoutFloor() {
        let playback = MobileDetailTrailerPlayback()
        playback.accept(inline, identity: "a", ambientAllowed: false)
        #expect(playback.state == .ready)
        playback.fallback(tmdbKey: nil)
        #expect(playback.state == .failed(.delivery))
    }

    @Test("candidates exhausted with a YouTube floor hands off instead of failing")
    func floorIsKept() {
        let playback = MobileDetailTrailerPlayback()
        playback.accept(inline, identity: "a", ambientAllowed: false)
        playback.fallback(tmdbKey: "yt")
        #expect(playback.state == .ready)
        playback.markHandoff(failed: true)
        #expect(playback.state == .failed(.handoff))
    }

    @Test("candidates exhausted hands off to the add-on's own YouTube id before the TMDB key")
    func addonYouTubeIsKept() {
        let playback = MobileDetailTrailerPlayback()
        playback.accept(inline, youtubeFallback: "addonYT", identity: "a", ambientAllowed: false)
        playback.fallback(tmdbKey: "tmdb")
        #expect(playback.resolved == .youtube("addonYT"))
        #expect(playback.state == .ready)
    }

    @Test("reset clears the failure and the answer, ready for a fresh resolution")
    func resetStartsOver() {
        let playback = MobileDetailTrailerPlayback()
        playback.accept(inline, identity: "a", ambientAllowed: false)
        playback.fallback(tmdbKey: nil)
        playback.reset()
        #expect(playback.trailer == nil)
        #expect(playback.resolved == .none)
        #expect(playback.state == .ready, "unanswered is not a failure")
        #expect(!playback.reconcile(identity: "a", ambientAllowed: false), "the next pass resolves again")
    }
}
