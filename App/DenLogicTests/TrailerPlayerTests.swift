import AVFoundation
import DenKit
import Testing
@testable import Den

private final class TrailerFixtureBundleToken {}

@Suite("Trailer player")
@MainActor
struct TrailerPlayerTests {
    @Test("inline trailers wait through an empty network buffer instead of becoming paused")
    func inlinePlaybackAutomaticallyRecoversFromStalls() {
        let model = TrailerPlayerModel()

        #expect(model.player.automaticallyWaitsToMinimizeStalling)
        model.expand {}
        model.collapse()
        #expect(model.player.automaticallyWaitsToMinimizeStalling)
        model.teardown()
    }

    @Test("a fullscreen trailer returns to Detail at the end instead of looping")
    func fullscreenCompletionIsOneShot() {
        let model = TrailerPlayerModel(
            url: URL(fileURLWithPath: "/tmp/den-trailer-completion-test.mp4"),
            startAt: 10
        )
        var dismissed = false
        model.expand { dismissed = true }
        let item = model.player.currentItem
        #expect(item != nil)

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)

        #expect(model.ambientEnded)
        #expect(model.player.rate == 0)
        #expect(dismissed)
        model.teardown()
    }

    /// A remembered trailer answer (or a billboard slide coming round) hands the player the same list again. A
    /// candidate that already failed is not asked a second time: with nothing else left, the slide is artwork.
    @Test("a trailer candidate that failed is not asked again this session")
    func failedCandidateIsSkippedOnReload() async throws {
        let refused = URL(fileURLWithPath: "/tmp/den-refused-trailer-\(UUID().uuidString).mp4")
        let first = TrailerPlayerModel(candidates: [refused], startAt: 0)
        var exhausted = 0
        first.onExhausted = { exhausted += 1 }
        let deadline = ContinuousClock.now + .seconds(10)
        while !first.failed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(first.failed, "the missing file never failed its player item")
        #expect(exhausted == 1, "the surface receives one terminal edge after the ordered candidates fail")
        first.teardown()

        let again = TrailerPlayerModel(candidates: [refused], startAt: 0)
        var rememberedExhaustion = 0
        again.onExhausted = { rememberedExhaustion += 1 }
        #expect(again.failed)
        #expect(rememberedExhaustion == 1,
                "a surface that installs after refusal filtering still receives the terminal edge")
        #expect(again.player.currentItem == nil, "the refused candidate was loaded again")
        again.teardown()
    }

    /// The same fixture list as the iOS `MobileTrailerCandidatePlayer` test: both players select through DenKit's
    /// `TrailerCandidateCursor`, so both must settle on the landscape file.
    @Test("selection skips a refused, a failed and a portrait candidate and plays the landscape one")
    func selectsTheSameCandidateAsMobile() async throws {
        let refused = URL(fileURLWithPath: "/tmp/den-refused-\(UUID().uuidString).mp4")
        RefusedTrailers.shared.record(refused)
        let missing = URL(fileURLWithPath: "/tmp/den-missing-\(UUID().uuidString).mp4")
        let portrait = try #require(Bundle(for: TrailerFixtureBundleToken.self)
            .url(forResource: "portrait", withExtension: "mp4"))
        let landscape = try #require(Bundle.main.url(forResource: "sample", withExtension: "mp4"))

        let model = TrailerPlayerModel(candidates: [refused, missing, portrait, landscape], startAt: 0)
        let deadline = ContinuousClock.now + .seconds(10)
        while model.url != landscape, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(model.url == landscape)
        // The landscape file's own shape read completes without moving on.
        try await Task.sleep(for: .milliseconds(500))
        #expect(model.url == landscape)
        #expect(!model.failed)
        #expect(RefusedTrailers.shared.playable([missing, portrait]) == [portrait],
                "a failed item is refused for the session; a portrait one is only skipped")
        model.teardown()
    }

    @Test("an inline trailer still fades to artwork without requesting fullscreen dismissal")
    func inlineCompletionKeepsItsExistingBehavior() {
        let model = TrailerPlayerModel(
            url: URL(fileURLWithPath: "/tmp/den-inline-trailer-completion-test.mp4"),
            startAt: 10
        )
        let item = model.player.currentItem
        #expect(item != nil)

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)

        #expect(model.ambientEnded)
        #expect(model.player.rate == 0)
        model.teardown()
    }
}
