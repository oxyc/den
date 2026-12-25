import AetherEngine
import DenKit
import UIKit

extension PlayerHostController {
    /// Everything `refreshTrackMenu` reads to draw the menu, as a cheap value: two builds from equal
    /// inputs are identical, so an equal value means the menu on screen is already right.
    struct TrackMenuInputs: Equatable {
        var audioTracks: [TrackInfo]
        var subtitleTracks: [TrackInfo]
        var neutralTracks: HearthPlaybackTracks?
        var activeAudio: Int?
        var subtitleChoice: SubtitleChoice
        var externalSubtitles: [PlayerHost.ExternalSub]
        var allowedLanguages: Set<String>
        var maxPerLanguage: Int
        var preferredLanguage: String?
        var smallerStreamTitle: String?
        var offersStreams: Bool
        var offersSharePlay: Bool
        var offersNextEpisode: Bool
        var offersResync: Bool
        var offersPictureInPicture: Bool
        var timingOffset: Double
        var localeIdentifier: String
    }

    func trackMenuInputs() -> TrackMenuInputs {
        TrackMenuInputs(
            audioTracks: engine.audioTracks, subtitleTracks: engine.subtitleTracks,
            neutralTracks: neutralTracks,
            activeAudio: selectedAudioID ?? engine.activeAudioTrackIndex,
            subtitleChoice: subtitleChoice, externalSubtitles: externalSubtitles,
            allowedLanguages: allowedSubtitleLanguages, maxPerLanguage: maxSubtitlesPerLanguage,
            preferredLanguage: meta.preferredSubtitleLanguage ?? meta.viewerLanguages.first,
            smallerStreamTitle: onSwitchToSmallerStream != nil ? smallerStreamTitle : nil,
            offersStreams: streams.count > 1 && onShowStreams != nil,
            offersSharePlay: player != nil && DenSharePlayCenter.isEnabled && onStartSharePlay != nil,
            offersNextEpisode: onNextEpisode != nil,
            offersResync: onResync != nil && subtitleResyncSource != nil,
            offersPictureInPicture: systemPlaybackOwner.route == .software
                && systemPlaybackOwner.isPictureInPictureAvailable,
            timingOffset: subtitleTimingOffset, localeIdentifier: locale.identifier)
    }
}
