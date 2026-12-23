import DenKit
import Foundation

/// Audio/subtitle tracks and the in-player stream picker — split from `PlayerModel` so that file stays
/// about loading and driving a source.
extension PlayerModel {
    var audioTracks: [MediaTrack] { hearthAudioTracks.isEmpty ? (backend?.audioTracks ?? []) : hearthAudioTracks }
    var subtitleTracks: [MediaTrack] {
        hearthSubtitleTracks.isEmpty ? (backend?.subtitleTracks ?? []) : hearthSubtitleTracks
    }
    func select(_ track: MediaTrack) {
        guard let handle = hearthTrackHandles[track.id], let hearthPlayback else {
            backend?.selectTrack(track)
            return
        }
        selectHearth(audio: track.kind == .audio ? handle : nil,
                     subtitle: track.kind == .subtitle ? handle : nil,
                     controller: hearthPlayback)
    }

    /// Turn subtitles off (only the AetherEngine backend has switchable embedded subtitles;
    /// AVPlayer uses its own native UI).
    func clearSubtitle() {
        if let hearthPlayback, !hearthTrackHandles.isEmpty {
            selectHearth(audio: nil, subtitle: "off", controller: hearthPlayback)
        } else {
            (backend as? AetherBackend)?.clearSubtitle()
        }
    }

    /// The candidate currently playing (index into the original `candidates`).
    var currentStreamIndex: Int { index }

    /// Switch to a specific candidate (the in-player stream picker), keeping the current playback
    /// position instead of restarting from the beginning.
    func selectStream(index: Int) {
        guard index >= 0, index < candidates.count, index != self.index else { return }
        let resumeAt = progress.time
        playbackSession.viewerChosen.insert(index)
        Task { await load(index: index, resumeAt: resumeAt) }
    }

    /// Load an external subtitle (OpenSubtitles etc.). Only the AetherEngine backend supports
    /// external subtitle sidecars; AVPlayer relies on embedded/HLS tracks (native UI).
    func addExternalSubtitle(_ url: URL) { (backend as? AetherBackend)?.addSubtitle(url: url) }

    func selectHearthAudio(_ handle: String) {
        guard let hearthPlayback else { return }
        selectHearth(audio: handle, subtitle: nil, controller: hearthPlayback)
    }

    func selectHearthSubtitle(_ handle: String?) {
        guard let hearthPlayback else { return }
        selectHearth(audio: nil, subtitle: handle ?? "off", controller: hearthPlayback)
    }

    private func selectHearth(
        audio: String?, subtitle: String?, controller: HearthPlaybackSessionController
    ) {
        let loadGen = generation
        let resumeAt = progress.time.isFinite && progress.time > 0 ? progress.time : nil
        Task {
            guard let initial = try? await controller.select(
                audio: audio, subtitle: subtitle, startAt: resumeAt
            ) else { return }
            await applyHearthTrackResult(initial, controller: controller, expectedGeneration: loadGen)
        }
    }

    private func applyHearthTrackResult(
        _ initial: HearthPlaybackSessionController.OpenResult,
        controller: HearthPlaybackSessionController,
        expectedGeneration: Int
    ) async {
        var current = initial
        var pollsRemaining = 15
        while generation == expectedGeneration {
            switch current {
            case .delivery(let delivery):
                let candidateURL = candidates[index]
                let unchangedURL = hearthDeliveryURLs[candidateURL] == delivery.url
                hearthDeliveryURLs[candidateURL] = delivery.url
                hearthRuntime.deliveryExpiresAt = delivery.expiresAt
                await refreshHearthTrackInventory(controller: controller)
                if unchangedURL {
                    applyHearthSubtitleDelivery()
                } else {
                    await load(index: index, resumeAt: progress.time, reuseHearthDelivery: true)
                }
                return
            case .external(let action):
                openExternalPlaybackAction(action)
                return
            case .failed(let representation):
                showToast(representation.failure?.displayText ?? "This track is unavailable.")
                return
            case .pending(let representation):
                showToast(representation.progressText ?? "Changing track…")
                guard representation.availability == .preparing, pollsRemaining > 0 else { return }
                pollsRemaining -= 1
                try? await Task.sleep(for: .seconds(1))
                guard generation == expectedGeneration,
                      let refreshed = try? await controller.refresh() else { return }
                current = refreshed
            }
        }
    }
}
