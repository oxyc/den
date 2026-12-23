import AetherEngine
import Combine
import DenKit

/// The "Switching decoder…" cover for one exact load, as tvOS's `AetherBackend` keeps it (#833): a stop or a new
/// load replaces the token, so an escalation from the retired load can never cover the release that replaced it.
extension MobileAetherBackend {
    /// Between the engine taking its software rebuild and that path's first frame, AVKit draws its failure glyph
    /// over the refused native item, so the player covers it.
    var isSwitchingDecoder: Bool {
        let settled: Bool
        switch engine.state {
        case .error, .idle, .ended: settled = true
        default: settled = engine.videoRoute == .software && engine.hasFirstFrameReadyForDisplay
        }
        return decoderSwitch.isSwitching(settled: settled)
    }

    func beginDecoderSwitchSession() {
        escalations?.cancel()
        let session = decoderSwitch.replaceSession()
        escalations = engine.softwarePathEscalations.sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.decoderSwitch.beginSwitch(for: session) else { return }
                DenLog.shared.info(.player, "mobile engine is switching to its software decoder")
            }
        }
    }

    func endDecoderSwitchSession() {
        escalations?.cancel()
        escalations = nil
        decoderSwitch.replaceSession()
    }
}
