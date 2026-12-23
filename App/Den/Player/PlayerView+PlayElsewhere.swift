import DenKit
import Foundation

/// Pausing when the same profile starts playing on another device, split from `PlayerView`.
extension PlayerView {
    /// Checked on the player's progress tick: a play another device of this profile's library began after this one,
    /// as the last library sync read it, pauses this player once, and the position is saved.
    func pauseIfPlayingElsewhere() {
        guard let model, let sync = progressTarget?.profile?.librarySync, var watch = remotePause else { return }
        defer { remotePause = watch }
        guard let play = watch.next(sync.remotePlays, now: Date()),
              model.pauseForPlayElsewhere(on: app.downloads.deviceName(play.device) ?? "another device") else { return }
        DenLog.shared.notice(.player, "play[\(playTraceID)] paused: device \(play.device) began playing")
        persistProgress()
    }
}
