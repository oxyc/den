import AVFoundation
import DenKit
import UIKit

struct CECScanPolicy {
    static let scanRate: Float = 8

    /// Paused playback stays paused, and a scan AVKit already started must be left entirely alone.
    static func shouldBegin(currentRate: Float, directionSupported: Bool) -> Bool {
        directionSupported && currentRate > 0 && abs(currentRate) <= 1.5
    }
}

/// AVKit, the iPhone Remote and HDMI-CEC can change the hosted AVPlayer without sending Den a
/// `UIPress`. A zero rate alone is not enough to call that a pause: AVFoundation also drops the
/// rate while buffering. The rate-change reason distinguishes an explicit transport command from
/// that automatic stall behaviour.
struct ExternalPausePolicy {
    static func shouldHonor(currentRate: Float, reason: AVPlayer.RateDidChangeReason?,
                            engineIsSteadilyPlaying: Bool) -> Bool {
        engineIsSteadilyPlaying && currentRate == 0 && reason == .setRateCalled
    }
}

/// HDMI-CEC remotes can report a held arrow as `pressesChanged` without making AVKit enter its
/// I-frame scan mode. Give AVKit the event first; if it still left the player at ordinary playback,
/// seed the same 8x scan rate the Siri Remote starts with. This is deliberately not a seek
/// accumulator: AVPlayer remains the transport and AetherEngine observes its native rate changes.
extension PlayerHostController {
    func offerCECScanFallback(for presses: Set<UIPress>) {
        guard let step = Self.seekStep(for: presses), !nativeTransportMissing else { return }
        let direction: Float = step < 0 ? -1 : 1

        // AVKit handles the press synchronously in `super.pressesChanged`. Yield once so a Siri
        // Remote's own 8x/24x scan wins; the fallback is only for a CEC hold that left rate at 1x.
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.beginCECScanFallbackIfNeeded(direction: direction)
        }
    }

    private func beginCECScanFallbackIfNeeded(direction: Float) {
        guard cecScanDirection == nil, let player = engine.currentAVPlayer else { return }
        let rate = player.rate
        guard let item = player.currentItem else { return }
        let supported = direction > 0 ? item.canPlayFastForward : item.canPlayFastReverse
        guard CECScanPolicy.shouldBegin(currentRate: rate, directionSupported: supported) else {
            if rate > 0, abs(rate) <= 1.5, !supported {
                DenLog.shared.info(.player,
                                   "play[\(playTraceID)] CEC scan unavailable direction=\(direction > 0 ? "forward" : "reverse")")
            }
            return
        }

        cecScanDirection = direction
        cecScanPlayer = player
        cecScanRestoreRate = rate
        let scanRate = direction * CECScanPolicy.scanRate
        DenLog.shared.info(.player, "play[\(playTraceID)] CEC hold -> native I-frame scan rate=\(scanRate)")
        player.rate = scanRate
    }

    func endCECScanFallback() {
        guard cecScanDirection != nil else { return }
        let restoreRate = cecScanRestoreRate
        DenLog.shared.info(.player, "play[\(playTraceID)] CEC hold ended -> rate=\(restoreRate)")
        cecScanPlayer?.rate = restoreRate
        cecScanDirection = nil
        cecScanPlayer = nil
        cecScanRestoreRate = 1
    }
}
