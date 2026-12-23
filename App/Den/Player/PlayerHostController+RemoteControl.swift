import AVFoundation
import AVKit
import Combine
import DenKit
import UIKit

/// Siri Remote and HDMI-CEC input routing. Kept apart from player setup so the host controller remains
/// a small coordinator while every input path still passes through the same transport state.
extension PlayerHostController {
    /// AVPlayerViewController owns system transport commands on the native route. Some of them—notably
    /// the iPhone Remote and HDMI-CEC—never enter this controller's responder chain, so mirror an explicit
    /// zero-rate command into Den before Aether's stall recovery can mistake it for an automatic pause.
    func observeExternalPause(on player: AVPlayer?) {
        nativeRateChangeSubscription = nil
        guard let player else { return }
        nativeRateChangeSubscription = NotificationCenter.default.publisher(
            for: AVPlayer.rateDidChangeNotification, object: player
        ).sink { [weak self, weak player] note in
            MainActor.assumeIsolated {
                guard let self, let player else { return }
                let reason = note.userInfo?[AVPlayer.rateDidChangeReasonKey]
                    as? AVPlayer.RateDidChangeReason
                let rate = player.rate
                self.logNativeRateChange(rate: rate, timeControlStatus: player.timeControlStatus, reason: reason)
                let engineIsPlaying = if case .playing = self.engine.state { true } else { false }
                guard ExternalPausePolicy.shouldHonor(currentRate: rate, reason: reason,
                                                       engineIsSteadilyPlaying: engineIsPlaying) else { return }
                DenLog.shared.info(.player,
                                   "play[\(self.playTraceID)] explicit native pause -> Den transport")
                self.onExternalPause?()
            }
        }
    }

    /// The presses this controller handles (Play/Pause, when a handler is wired) and everything else.
    func splitRemotePresses(_ presses: Set<UIPress>) -> (ours: Set<UIPress>, rest: Set<UIPress>) {
        guard onTogglePlayPause != nil else { return ([], presses) }
        let ours = presses.filter { $0.type == .playPause }
        return (ours, presses.subtracting(ours))
    }

    /// Playback items appended after audio/subtitle/stream groups. Transport-bar items render as icon
    /// buttons, so use symbols which remain clear on the focus pill.
    var playbackMenuItems: [UIMenuElement] {
        let config = UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        func icon(_ name: String) -> UIImage? { UIImage(systemName: name, withConfiguration: config) }
        var items: [UIMenuElement] = [
            UIAction(title: "Play from Start", image: icon("gobackward")) { [weak self] _ in
                Task { @MainActor in
                    self?.onSeek?(0)
                    // Reload when possible because a second seek cannot recover an already-wedged seek.
                    if let restart = self?.onPlayFromStart { restart() } else { await self?.engine.seek(to: 0) }
                }
            },
        ]
        if systemPlaybackOwner.route == .software,
           systemPlaybackOwner.isPictureInPictureAvailable {
            items.append(UIAction(title: String(localized: "Picture in Picture"),
                                  image: icon("pip.enter")) { [weak self] _ in
                self?.systemPlaybackOwner.startPictureInPicture()
            })
        }
        if onNextEpisode != nil {
            let traceID = playTraceID
            // Read when chosen, so a refreshed closure needs no menu rebuild (see `refreshTrackMenu`).
            items.append(UIAction(title: "Next Episode", image: icon("forward.end")) { [weak self] _ in
                DenLog.shared.info(.player, "play[\(traceID)] manual next episode requested")
                self?.onNextEpisode?()
            })
        }
        return items
    }
}
