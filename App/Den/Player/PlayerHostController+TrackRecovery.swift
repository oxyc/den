import AetherEngine
import DenKit
import Foundation

/// Recovery for a container that starts playing but never enumerates its tracks.
///
/// Zero audio tracks while audio is audibly playing is not a description of any real file — it means
/// the demuxer's track list never populated. Observed on a release that played for four minutes with
/// no subtitles at all, where reloading the identical source enumerated 33 SRT tracks in under two
/// seconds. Switching stream and back is the manual version of this fix, and it is what the viewer
/// is otherwise left to discover.
extension PlayerHostController {
    /// Rebuild the track menu once the engine has finished enumerating (its async populate can land
    /// after the last state change, which is why MULTi files showed no audio options), then check
    /// whether it ever enumerated at all.
    func refreshTrackInventory() {
        if neutralTracks != nil {
            let audioCount = engine.audioTracks.count
            let subtitleCount = engine.subtitleTracks.count
            if audioCount != lastAudioCount || subtitleCount != lastSubtitleCount {
                lastAudioCount = audioCount
                lastSubtitleCount = subtitleCount
                logTracks()
                onNeutralEngineTracksUpdated?()
            }
            refreshTrackMenu()
            return
        }
        let audioCount = engine.audioTracks.count
        let subtitleCount = engine.subtitleTracks.count
        if audioCount != lastAudioCount || subtitleCount != lastSubtitleCount {
            let ownTracksArrived = subtitleCount != lastSubtitleCount
            lastAudioCount = audioCount
            lastSubtitleCount = subtitleCount
            logTracks()
            refreshTrackMenu()
            if ownTracksArrived, autoPickedSidecar { automaticSidecarNeedsReview = true }
        }
        recoverFromEmptyTrackList(audioCount: audioCount, subtitleCount: subtitleCount)
    }

    /// Re-demux once, at the same position, when nothing enumerated. Once per container, so it
    /// cannot loop on a file that genuinely has no tracks.
    private func recoverFromEmptyTrackList(audioCount: Int, subtitleCount: Int) {
        guard !didRedemuxForEmptyTracks else { return }
        // The counts first: they are already in hand, and a file that enumerated is the steady state of
        // every tick. Reading the engine's published phase before them cost that read 30 times a second.
        guard audioCount == 0, subtitleCount == 0 else {
            trackWatchStartedAt = nil   // it enumerated; nothing to recover
            return
        }
        guard engine.playbackPhase == .playing else { return }
        guard let since = trackWatchStartedAt else {
            trackWatchStartedAt = Date()
            return
        }
        guard Date().timeIntervalSince(since) >= Self.emptyTrackGrace else { return }
        didRedemuxForEmptyTracks = true
        DenLog.shared.subtitle(.info, .trackEnumerationRetry(after: Self.emptyTrackGrace))
        Task { @MainActor in try? await self.engine.reloadAtCurrentPosition() }
    }

    /// Long enough that a slow container finishes enumerating on its own — the healthy case lands in
    /// under two seconds — and short enough that the viewer is still in the opening titles.
    static let emptyTrackGrace: TimeInterval = 8
}
