import Foundation
import Testing
import UIKit
@testable import Den

/// The transport Den draws when AVKit can't: the software decode path has no `AVPlayer`, so no scrubber,
/// no duration and no seek came with it. These cover the parts that are decidable without a player.
@MainActor
@Suite("Software transport (VX-15)")
struct SoftwareTransportTests {
    @Test("seeking stays inside the media")
    func test_seekClamping() {
        let duration = 3600.0
        #expect(SoftwareTransportView.seekTarget(from: 100, by: 10, duration: duration) == 110)
        #expect(SoftwareTransportView.seekTarget(from: 100, by: -10, duration: duration) == 90)
        // Never before the start…
        #expect(SoftwareTransportView.seekTarget(from: 3, by: -10, duration: duration) == 0)
        // …and never onto the last frame, which wedges the engine exactly as a past-the-end resume does.
        #expect(SoftwareTransportView.seekTarget(from: 3598, by: 10, duration: duration) == 3595)
    }

    /// A duration the engine hasn't resolved yet must not clamp every seek to zero.
    @Test("an unknown duration still allows seeking forward")
    func test_seekWithUnknownDuration() {
        #expect(SoftwareTransportView.seekTarget(from: 100, by: 10, duration: 0) == 110)
        #expect(SoftwareTransportView.seekTarget(from: 5, by: -10, duration: 0) == 0)
    }

    /// Left and right are the only presses this path claims — taking others would swallow Menu, and
    /// stealing them on the native route would seek twice per press.
    @Test("only the arrows ask for a seek, and they ask in the right direction")
    func test_seekStepFromPresses() {
        #expect(PlayerHostController.seekStep(for: []) == nil)
        #expect(PlayerHostController.seekStep(for: [press(.select)]) == nil)
        #expect(PlayerHostController.seekStep(for: [press(.menu)]) == nil)
        #expect(PlayerHostController.seekStep(for: [press(.rightArrow)]) == PlayerHostController.softwareSeekStep)
        #expect(PlayerHostController.seekStep(for: [press(.leftArrow)]) == -PlayerHostController.softwareSeekStep)
    }

    /// A press set can carry more than one button; a seek must still be found among them.
    @Test("an arrow inside a mixed press set is still honoured")
    func test_mixedPressSet() {
        #expect(PlayerHostController.seekStep(for: [press(.select), press(.leftArrow)])
                == -PlayerHostController.softwareSeekStep)
    }

    @Test("CEC scan fallback only seeds ordinary playing transport")
    func test_cecScanFallbackPolicy() {
        #expect(CECScanPolicy.shouldBegin(currentRate: 1, directionSupported: true))
        #expect(!CECScanPolicy.shouldBegin(currentRate: 0, directionSupported: true),
                "a held arrow must never resume paused playback")
        #expect(!CECScanPolicy.shouldBegin(currentRate: 8, directionSupported: true),
                "AVKit's own scan must win")
        #expect(!CECScanPolicy.shouldBegin(currentRate: 1, directionSupported: false))
    }

    @Test("only an explicit zero-rate change is a system pause")
    func test_externalPausePolicy() {
        #expect(ExternalPausePolicy.shouldHonor(currentRate: 0, reason: .setRateCalled,
                                                engineIsSteadilyPlaying: true))
        #expect(!ExternalPausePolicy.shouldHonor(currentRate: 1, reason: .setRateCalled,
                                                 engineIsSteadilyPlaying: true),
                "an explicit play must not be turned back into a pause")
        #expect(!ExternalPausePolicy.shouldHonor(currentRate: 0, reason: nil,
                                                 engineIsSteadilyPlaying: true),
                "an unexplained buffering rate drop is owned by stall recovery")
        #expect(!ExternalPausePolicy.shouldHonor(currentRate: 0, reason: .setRateCalled,
                                                 engineIsSteadilyPlaying: false),
                "Aether's own load/seek transitions must not become viewer pauses")
    }

    @Test("VoiceOver hears one element with the state and both times")
    func test_accessibilityReadsAsOneElement() {
        let view = SoftwareTransportView()
        view.update(position: 754, duration: 3723, isPaused: false)
        #expect(view.isAccessibilityElement)
        #expect(view.accessibilityLabel == "Playing")
        #expect(view.accessibilityValue == "12:34 elapsed, 49:29 remaining")
        view.update(position: 9, duration: 0, isPaused: true)
        #expect(view.accessibilityLabel == "Paused")
        #expect(view.accessibilityValue == "0:09 elapsed", "no remaining time before the duration is known")
    }

    private func press(_ type: UIPress.PressType) -> UIPress {
        let press = StubPress()
        press.stubbedType = type
        return press
    }

    /// `UIPress.type` is read-only, so a stub overrides it — the alternative is not testing the mapping.
    private final class StubPress: UIPress {
        var stubbedType: UIPress.PressType = .select
        override var type: UIPress.PressType { stubbedType }
    }
}
