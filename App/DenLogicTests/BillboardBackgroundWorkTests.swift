import AVFoundation
import Testing
@testable import Den

@Suite("Billboard background work")
struct BillboardBackgroundWorkTests {
    @Test("a full-screen player stops billboard rotation, resolve and prepare work")
    @MainActor
    func playerStopsBackgroundWork() async {
        var calls = 0

        #expect(BillboardBackgroundWork.allowed(playerPresented: false))
        #expect(!BillboardBackgroundWork.allowed(playerPresented: true))
        #expect(!(await BillboardBackgroundWork.performIfAllowed(false) { calls += 1 }))
        #expect(calls == 0, "the trailer resolve/prepare boundary was not entered under the player")

        #expect(await BillboardBackgroundWork.performIfAllowed(true) { calls += 1 })
        #expect(calls == 1, "billboard work resumes once the player is gone")
    }

    /// The title page stays mounted under the player cover, so its ambient trailer was never stopped and kept
    /// decoding under the film; every black-picture start on the Apple TV began on a title page with one.
    @Test("a title page's trailer holds no player item while the player is up, and gets it back after")
    @MainActor
    func playerReleasesTheTitlePageTrailer() {
        let url = URL(fileURLWithPath: "/tmp/den-detail-trailer-under-cover.mp4")
        let trailer = TrailerPlayerModel(url: url, startAt: 10)
        #expect(trailer.player.currentItem != nil)

        BillboardBackgroundWork.apply(allowed: BillboardBackgroundWork.allowed(playerPresented: true), to: trailer)
        #expect(trailer.player.currentItem == nil, "the trailer kept its item under the player")
        #expect(trailer.player.rate == 0)

        BillboardBackgroundWork.apply(allowed: BillboardBackgroundWork.allowed(playerPresented: false), to: trailer)
        let restored = trailer.player.currentItem?.asset as? AVURLAsset
        #expect(restored?.url == url, "the trailer did not come back once the player was gone")
        trailer.teardown()
    }

    @Test("a trailer that played through comes back paused on the artwork")
    @MainActor
    func endedTrailerComesBackPaused() {
        let trailer = TrailerPlayerModel(url: URL(fileURLWithPath: "/tmp/den-ended-trailer-under-cover.mp4"),
                                         startAt: 10)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: trailer.player.currentItem)
        #expect(trailer.ambientEnded)

        BillboardBackgroundWork.apply(allowed: false, to: trailer)
        BillboardBackgroundWork.apply(allowed: true, to: trailer)
        #expect(trailer.player.currentItem != nil)
        #expect(trailer.ambientEnded)
        #expect(trailer.player.rate == 0)
        trailer.teardown()
    }
}
