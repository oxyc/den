import AVKit
import DenKit

extension PlayerHostController {
    func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        guard systemPlaybackOwner.route != .software, let player = engine.currentAVPlayer,
              beginNativePictureInPicture(player: player) else { return }
        engine.pictureInPictureActive = true
        systemPlaybackOwner.setNativePictureInPictureActive(true)
        onPictureInPictureChange?(true)
    }

    func playerViewControllerDidStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
        _ = nativePictureInPictureAuthority.didStart()
    }

    func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
        let stoppedCurrentPlayer = nativePictureInPictureAuthority.didStop()
        guard !systemPlaybackOwner.isPictureInPictureActive, stoppedCurrentPlayer else { return }
        engine.pictureInPictureActive = false
        systemPlaybackOwner.setNativePictureInPictureActive(false)
        onPictureInPictureChange?(false)
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        let receipt = nativePictureInPictureAuthority.failedToStart()
        guard !systemPlaybackOwner.isPictureInPictureActive, let receipt else { return }
        engine.pictureInPictureActive = false
        systemPlaybackOwner.setNativePictureInPictureActive(false)
        onPictureInPictureChange?(false)
        DenLog.shared.warning(.player, "Picture in Picture failed: \(error.localizedDescription)")
        publishPictureInPictureFailureNotice(authority: .native(receipt), retry: { [weak self] in
            // AVPlayerViewController has no public programmatic start API. Re-arm its native control and
            // restore Den's playback surface so Retry returns to the exact action instead of dead-ending.
            guard let self, self.nativePictureInPictureAuthority.consumeFailure(receipt) else { return }
            self.allowsPictureInPicturePlayback = false
            self.allowsPictureInPicturePlayback = self.player != nil
            self.onRestorePictureInPicture?()
        }, dismiss: { [weak self] in
            _ = self?.nativePictureInPictureAuthority.consumeFailure(receipt)
        })
    }

    /// Keep the SwiftUI player/model alive behind the system PiP window. The default dismissal tears down
    /// PlayerView, which intentionally stops its stream in `onDisappear`.
    func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(
        _ playerViewController: AVPlayerViewController
    ) -> Bool { false }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        onRestorePictureInPicture?()
        completionHandler(true)
    }
}
