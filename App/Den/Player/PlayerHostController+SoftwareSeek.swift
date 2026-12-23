import AetherEngine
import AVKit
import UIKit

/// Seeking on the software path, where there is no `AVPlayer` to ask (VX-15). Split from
/// `PlayerHostController` so that file stays about hosting the player.
extension PlayerHostController {
    /// The seek a press set asks for, or nil when it asks for none.
    static func seekStep(for presses: Set<UIPress>) -> Double? {
        if presses.contains(where: { $0.type == .rightArrow }) { return softwareSeekStep }
        if presses.contains(where: { $0.type == .leftArrow }) { return -softwareSeekStep }
        return nil
    }

    /// Seek the engine directly — there is no `AVPlayer` to ask on this path.
    func seekSoftware(by step: Double) {
        let target = SoftwareTransportView.seekTarget(from: engine.clock.sourceTime, by: step,
                                                      duration: engine.duration)
        revealTransportBriefly()   // scrubbing blind is worse than not scrubbing
        Task { await engine.seek(to: target) }
    }

}
