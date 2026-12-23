import DenKit
import Foundation

/// How `PlayerModel` gets its engine. One backend is built on first use and reused across every
/// fallback, so a source switch reloads the same engine rather than standing up a new one.
extension PlayerModel {
    /// The single AetherEngine backend, created on first use and reused thereafter. One engine
    /// plays everything — it routes native containers (HLS/mp4/HEVC) to AVPlayer internally and
    /// decodes the rest with FFmpeg + VideoToolbox — so there's no per-container engine split,
    /// and the one transport (with the audio/subtitle picker) is always the player UI.
    func resolveBackend() -> (any PlayerBackend)? {
        if let existing = sharedBackend { return existing }
        let made: any PlayerBackend
        if let override = makeBackendOverride {
            made = override(.universal)
        } else {
            do {
                made = try PlayerEngines.makeUniversalBackend()
            } catch {
                log.error(.player, "\(PlayerEngines.universalEngineName) failed to initialise: "
                          + "\(error.localizedDescription)")
                return nil
            }
        }
        sharedBackend = made
        return made
    }

    /// Reset the reused backend before a load and hand it this load's audio-language order. Per load, not
    /// once: the engine picks the first-frame audio track from its single probe, and a reload must open on the
    /// language being heard (the test fake ignores the cast).
    func prepareForLoad(_ target: any PlayerBackend) {
        target.stop()
        (target as? AetherBackend)?.preferredAudioLanguages = audioLanguagesForLoad
        (target as? AetherBackend)?.preferredSubtitleLanguages = subtitleLanguagesForLoad
        let segments = playbackSession.readAheadSegments(duration: progress.duration)
        (target as? AetherBackend)?.forwardBufferSegments = segments
        if segments != PlaybackSession.standardReadAhead {
            log.info(.player, "source \(index) reads the whole source ahead: the link is close to or under its bitrate")
        }
    }

    /// What each load hands the engine for its first-frame audio pick: the language being heard first, then
    /// the session's preference order.
    var audioLanguagesForLoad: [String] {
        TrackAutoPick.audioLanguagesForLoad(kept: keptAudioLanguage, preferred: preferredAudioLanguages)
    }

    /// The manual choice belongs to this exact PlayerModel. It cannot leak across replacement, but a source
    /// reload in this same session prepares the newly chosen language at Aether's native ordinal zero.
    var subtitleLanguagesForLoad: [String] {
        keptSubtitleLanguages ?? preferredSubtitleLanguages
    }
}
