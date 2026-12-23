import Foundation

public enum ScrobbleAction: String, Sendable { case start, pause, stop }

/// Emits playback scrobble events (M4-03). The player calls this on start/pause/stop; the
/// production impl fans out to the connected trackers, a recording double proves the player drives it.
public protocol Scrobbling: Sendable {
    func scrobble(_ action: ScrobbleAction, progress: Double) async
}
