import AVFAudio
import DenKit
import Foundation

/// The player's audio session, switched on one serial queue off the main thread.
///
/// `setActive` is an XPC round trip to mediaserverd, and deactivating renegotiates the HDMI audio link. Made on
/// the main thread at every player close, the release sat inside a 450–800 ms main-thread block on the Apple TV,
/// and since it ran before the engine stopped, the outgoing AVPlayer's pause waited behind it too. One serial
/// queue keeps the order the calls were made in, so a binge hand-off's release of the old player's session
/// always lands before the next player's activation, never after it.
enum PlaybackAudioSession {
    private static let queue = DispatchQueue(label: "fi.oxy.den.audio-session", qos: .userInitiated)

    static func activate() {
        queue.async {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback)
                try session.setActive(true)
            } catch {
                DenLog.shared.warning(.player, "audio session activation failed: \(error.localizedDescription)")
            }
        }
    }

    /// Call once playback has stopped: deactivating under running I/O is what made the release slow.
    static func deactivate() {
        queue.async {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                DenLog.shared.warning(.player, "audio session deactivation failed: \(error.localizedDescription)")
            }
        }
    }

    /// Returns once every activation and release asked for so far has run.
    static func settled() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}
