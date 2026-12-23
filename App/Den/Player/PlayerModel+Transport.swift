import DenKit
import Foundation

/// Play/pause, split from `PlayerModel` so that file stays about driving a source through its
/// lifecycle — and inside its length gate.
extension PlayerModel {
    /// Resume percentage for the trackers (0…100); 0 when the duration is unknown, 100 once the credits are reached.
    var progressPct: Double {
        guard progress.duration > 0 else { return 0 }
        return creditsReached ? 100 : progress.time / progress.duration * 100
    }

    /// Whether the playhead is in the end credits — leaving there counts as finishing the title. The start
    /// comes from SkipDB's outro or, failing that, a container chapter named like the credits.
    var creditsReached: Bool {
        let chapters = (backend as? AetherBackend)?.engine.mediaChapters
            .map { (name: $0.name, start: $0.startSeconds) } ?? []
        return WatchCompletion.reachedCredits(time: progress.time, duration: progress.duration,
                                              outro: skipSegments.byKind[.outro]?.start, chapters: chapters)
    }

    /// Emit a scrobble, serialised behind the previous one.
    func emitScrobble(_ action: ScrobbleAction) {
        guard let scrobbler else { return }
        let pct = progressPct
        let previous = scrobbleTask
        scrobbleTask = Task {
            await previous?.value
            await scrobbler.scrobble(action, progress: pct)
        }
    }

    /// Every transport action below is the viewer's, so each first ends a hold to buffer (`PlaybackSession.endHold`):
    /// from then on the engine's paused state is theirs and is never resumed for them.
    func togglePlayPause() {
        playbackSession.endHold()
        guard let backend else { return }
        // Set state explicitly — backend.state can lag a frame, and a stale read drove the
        // controls' auto-hide to the wrong branch.
        if case .playing = backend.state {
            log.info(.player, "transport: explicit pause requested")
            state = .paused
            backend.pause()
            emitScrobble(.pause)
        } else {
            if renewExpiredHearthSessionIfNeeded() { return }
            log.info(.player, "transport: explicit play requested (backend=\(String(describing: backend.state)))")
            backend.play()
            state = .playing
            emitScrobble(.start)
        }
    }

    /// Idempotent system transport actions. Siri, Now Playing and SharePlay can deliver the same command
    /// more than once; treating those as toggles would immediately undo a successful request.
    func play() {
        playbackSession.endHold()
        guard let backend, state != .playing else { return }
        if renewExpiredHearthSessionIfNeeded() { return }
        log.info(.player, "transport: system play requested")
        backend.play()
        state = .playing
        emitScrobble(.start)
    }

    func pause() {
        playbackSession.endHold()
        guard let backend, state != .paused else { return }
        log.info(.player, "transport: system pause requested")
        backend.pause()
        state = .paused
        emitScrobble(.pause)
    }

    /// Honor a pause already issued by AVKit/MediaRemote/HDMI-CEC. Unlike `togglePlayPause`, this can never
    /// resume playback if duplicate system notifications arrive. Reissuing pause through the backend also
    /// updates Aether's transport intent, preventing its bounded stall recovery from replaying the video.
    func honorExternalPause() {
        playbackSession.endHold()
        guard let backend, case .playing = state else { return }
        log.info(.player, "transport: explicit external pause requested")
        state = .paused
        backend.pause()
        emitScrobble(.pause)
    }

    /// Pause because the same profile started playing on `device`: tvOS says nothing when the TV switches to another
    /// input, so this is how the TV learns the viewer moved. Never resumes; the player stays where it
    /// is. False when it was not playing.
    @discardableResult
    func pauseForPlayElsewhere(on device: String) -> Bool {
        playbackSession.endHold()
        guard let backend, case .playing = state else { return false }
        log.info(.player, "transport: paused, playing on another device")
        state = .paused
        backend.pause()
        emitScrobble(.pause)
        toastMessage = "Paused — playing on \(device)"
        return true
    }
}
