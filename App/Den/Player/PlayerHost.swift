import AVKit
import AetherEngine
import DenKit
import SwiftUI

/// Lets SwiftUI's exit command close UIKit's timing HUD. HDMI-CEC remotes can emit only the former
/// (with no `.menu` UIPress), so merely suppressing the outer player dismissal leaves their Back key inert.
@MainActor
final class SubtitleTimingBridge {
    weak var controller: PlayerHostController?

    /// AVKit otherwise animates its transport back into view while the engine disappears underneath it. Closing
    /// the chrome first makes teardown a picture-only transition and avoids several redundant controls layouts.
    func prepareForPlaybackStop() {
        guard let controller else { return }
        controller.invalidateSubtitleResyncSession()
        UIView.performWithoutAnimation { controller.showsPlaybackControls = false }
    }

    @discardableResult
    func dismissIfActive() -> Bool {
        guard let controller, controller.subtitleTimingState.isAdjusting else { return false }
        controller.finishSubtitleTimingAdjustment()
        return true
    }
}

/// Bridges `PlayerHostController` into SwiftUI.
struct PlayerHost: UIViewControllerRepresentable {
    let engine: AetherEngine
    var locale: Locale = .current
    var playTraceID: String = "untracked"
    var meta = PlayerMeta()
    /// Addon (OpenSubtitles) subtitles offered alongside the embedded tracks.
    var externalSubtitles: [ExternalSub] = []
    /// The stream index those addon results were resolved against. A source switch changes the file hash and
    /// release name, so results from the previous stream must not be offered while the replacement lookup runs.
    var externalSubtitleStreamID: Int?
    /// True when no addon lookup will ever publish (disabled, or no title id): the inventory is final.
    var externalSubtitleLookupSkipped = false
    /// Subtitle-language allow-list (canonical codes); empty = show every language.
    var shownSubtitleLanguages: Set<String> = []
    /// Max subtitle rows per language in the picker (0 = all).
    var maxSubtitlesPerLanguage: Int = 3
    /// Selectable streams (dead ones already filtered out) + which is currently playing. Used
    /// for the menu's visibility + the Info-panel file name; selection happens in the sheet.
    var streams: [Stream] = []
    var currentStream: Int = 0
    /// Neutral session-scoped tracks use Hearth's opaque handles, never engine track ids.
    var neutralTracks: HearthPlaybackTracks?
    var onSelectNeutralAudio: ((String) -> Void)?
    var onSelectNeutralSubtitle: ((String?) -> Void)?
    var onNeutralEngineTracksUpdated: (() -> Void)?
    /// Exact source currently feeding the player. Subtitle re-sync requests bind to this value in
    /// addition to the controller's monotonic source generation, so a stream-index ABA cannot publish.
    var subtitleResyncSource: SubtitleResyncSource?
    /// Open the full-screen stream picker (nil hides the menu entry).
    var onShowStreams: (() -> Void)?
    /// One-click switch to a smaller release in the transport bar when the current stream can't keep up.
    var smallerStreamTitle: String?
    var onSwitchToSmallerStream: (() -> Void)?
    /// Dismiss the player and open the title's detail page (nil hides the button).
    var onShowDetails: (() -> Void)?
    /// Label for the transport-bar Skip button while a segment is under the playhead (nil hides it).
    var skipLabel: String?
    /// Whole seconds left on the optional auto-skip countdown, drawn inside the one native Skip action.
    var skipCountdown: Int?
    /// Invoked when the Skip button is pressed — jumps past the active segment.
    var onSkip: (() -> Void)?
    /// Cancels automation while leaving the manual Skip action available.
    var onCancelSkip: (() -> Void)?
    /// Runs the manual audio/video pipeline rebuild through `PlayerModel`, which owns outcome and lifetime fencing.
    var onAVResync: (() -> Void)?
    /// Invoked to re-sync the selected addon subtitle against the stream audio (Tier 2). The controller
    /// owns the task and publishes its outcome only while the request still owns every captured input.
    var onResync: ((SubtitleResyncRequest) async -> SubtitleResyncOutcome)?
    /// Runs only after the controller proves that the result still owns the player/source/audio/subtitle.
    /// Receipt and notice publication live here so stale work cannot mutate either one before that proof.
    var onResyncStarted: ((SubtitleResyncRequest) -> Void)?
    var onResyncPublished: ((SubtitleResyncRequest, SubtitleResyncOutcome) -> Void)?
    /// Invoked when the user manually picks a subtitle (its language) or turns them off (nil), so the
    /// app can persist the choice as the preferred subtitle language and restore it next time.
    var onSubtitleLanguageChange: ((String?) -> Void)?
    /// Invoked with the audio language now being heard (see `PlayerHostController.keptAudioLanguage`).
    var onAudioLanguageChange: ((String?) -> Void)?
    /// Invoked with the source index when that file's audio is only in a language nobody asked for.
    var onForeignOnlyAudio: ((TrackAutoPick.ForeignOnlyAudio, Int) -> Void)?
    /// Invoked when the user picks "Next Episode" in the transport bar. nil (movie / no next) hides it.
    var onNextEpisode: (() -> Void)?
    /// Invoked by the remote's dedicated Play/Pause button (see `PlayerHostController.pressesBegan`).
    var onTogglePlayPause: (() -> Void)?
    /// Invoked when AVKit changes the native player's rate directly, bypassing Den's responder chain.
    var onExternalPause: (() -> Void)?
    /// Invoked on any viewer input the controller sees (see `PlayerHostController.onRemoteInput`).
    var onRemoteInput: (() -> Void)?
    var onPictureInPictureChange: ((Bool) -> Void)?
    var onRestorePictureInPicture: (() -> Void)?
    var onStartSharePlay: (() -> Void)?
    var subtitleTimingBridge: SubtitleTimingBridge
    /// Invoked just before a transport seek, so the model can stop reading the resulting buffer drain and
    /// playhead jump as a failing stream.
    var onSeek: ((Double) -> Void)?
    /// Invoked by the transport's "Play from Start", which reloads rather than seeks — the item is wanted
    /// exactly when a seek is what's stuck.
    var onPlayFromStart: (() -> Void)?
    let onExit: () -> Void

    /// An external subtitle the addon layer resolved (e.g. an OpenSubtitles .srt). The detail fields
    /// (nil/false for generic addons) drive the ranking order and the picker's per-row detail line.
    struct ExternalSub: Equatable, Identifiable, Sendable {
        let id: String
        let language: String
        let url: URL
        var release: String?
        var hd: Bool = false
        var hashMatch: Bool = false
        var trusted: Bool = false
        var downloads: Int = 0
        var machineTranslated: Bool = false
        /// Partial-dialogue tracks: useful for the untranslated parts of a dub, wrong as a full transcript.
        var foreignPartsOnly: Bool = false
        var looksDubbed: Bool = false
        /// A previously confirmed server alignment already baked into `url`; shown as the timing baseline.
        var resyncedOffset: Double?

        init(id: String, language: String, url: URL, release: String? = nil, hd: Bool = false,
             hashMatch: Bool = false, trusted: Bool = false, downloads: Int = 0,
             machineTranslated: Bool = false, foreignPartsOnly: Bool = false,
             looksDubbed: Bool = false, resyncedOffset: Double? = nil) {
            self.id = id
            self.language = language
            self.url = url
            self.release = release
            self.hd = hd
            self.hashMatch = hashMatch
            self.trusted = trusted
            self.downloads = downloads
            self.machineTranslated = machineTranslated
            self.foreignPartsOnly = foreignPartsOnly
            self.looksDubbed = looksDubbed
            self.resyncedOffset = resyncedOffset
        }

        var isPartial: Bool { foreignPartsOnly || looksDubbed }
    }

    /// A server-aligned subtitle and the correction already baked into that returned file. The
    /// controller displays `offset` as the baseline but does not apply it again during rendering.
    struct ResyncedSubtitle: Equatable, Sendable {
        let url: URL
        let offset: Double?
    }

    /// Both the stable release key and the live route are kept: the former survives ticket rotation,
    /// while the latter distinguishes two active sources when an addon could not supply a release key.
    struct SubtitleResyncSource: Equatable, Sendable {
        let streamID: Int
        let streamURL: URL
        let releaseIdentity: String?
    }

    struct SubtitleResyncRequest: Equatable, Sendable {
        let sessionID: UUID
        let sourceGeneration: UInt64
        let source: SubtitleResyncSource
        let audioStreamIndex: Int?
        let subtitle: ExternalSub
        let sequence: UInt64
        let contentKey: String?
    }

    enum SubtitleResyncFailureReason: Equatable, Sendable {
        case invalidSubtitleURL
        case network
        case alignment
        case referenceUnavailable
        case serviceUnavailable
        case http(Int)
        case service
    }

    enum SubtitleResyncOutcome: Equatable, Sendable {
        case synced(url: URL, viaSparse: Bool, offset: Double?)
        case failed(SubtitleResyncFailureReason)
    }

    /// A resolved source for the title — `id` is its index into the original candidate list.
    struct Stream: Equatable, Identifiable {
        let id: Int
        let label: String
        /// Structured badges (resolution / HDR / audio / size) from the addon; empty for a direct
        /// link, where the picker falls back to parsing `label`.
        var metadata: StreamMetadata = StreamMetadata()
        /// Hearth display copy is presentation only and must never be parsed back into media facts.
        var usesSourcePresentation = false
        /// Producer presentation copy and neutral availability controls, matching the Sources screen.
        var presentation: SourcePresentation?
        var sourceControl: SourceControl?
        /// Canonical identity (`opt:<sourceOptionID>`, `file:<filename>`, or URL) matching playback memories.
        var streamIdentity: String?
    }

    func makeUIViewController(context: Context) -> PlayerHostController {
        DenLog.shared.notice(.player, "play[\(playTraceID)] creating PlayerHostController")
        let controller = PlayerHostController(engine: engine, meta: meta, locale: locale,
                                              onShowStreams: onShowStreams,
                                              onShowDetails: onShowDetails, onExit: onExit,
                                              playTraceID: playTraceID)
        subtitleTimingBridge.controller = controller
        return controller
    }
    func updateUIViewController(_ controller: PlayerHostController, context: Context) {
        controller.setLocale(locale)
        controller.setMeta(meta)
        controller.onResync = onResync
        controller.onAVResync = onAVResync
        controller.onSubtitleLanguageChange = onSubtitleLanguageChange
        controller.onAudioLanguageChange = onAudioLanguageChange
        controller.onForeignOnlyAudio = onForeignOnlyAudio
        controller.onNextEpisode = onNextEpisode
        controller.onTogglePlayPause = onTogglePlayPause
        controller.onExternalPause = onExternalPause
        controller.onRemoteInput = onRemoteInput
        controller.onPictureInPictureChange = onPictureInPictureChange
        controller.onRestorePictureInPicture = onRestorePictureInPicture
        controller.onStartSharePlay = onStartSharePlay
        subtitleTimingBridge.controller = controller
        controller.onSeek = onSeek
        controller.onPlayFromStart = onPlayFromStart
        controller.setStreams(streams, current: currentStream)
        controller.setSmallerStreamAction(title: smallerStreamTitle, action: onSwitchToSmallerStream)
        controller.setNeutralTracks(
            neutralTracks, onAudio: onSelectNeutralAudio, onSubtitle: onSelectNeutralSubtitle,
            onEngineTracksUpdated: onNeutralEngineTracksUpdated
        )
        controller.setSubtitleResyncSource(subtitleResyncSource)
        controller.setSubtitleOptions(external: externalSubtitles, sourceStream: externalSubtitleStreamID,
                                      currentStream: currentStream, lookupSkipped: externalSubtitleLookupSkipped,
                                      allowedLanguages: shownSubtitleLanguages,
                                      maxPerLanguage: maxSubtitlesPerLanguage)
        controller.setSkip(label: skipLabel, countdown: skipCountdown, onSkip: onSkip, onCancel: onCancelSkip)
        controller.onResyncStarted = onResyncStarted
        controller.onResyncPublished = onResyncPublished
    }

    static func dismantleUIViewController(_ controller: PlayerHostController, coordinator: ()) {
        controller.stopObservingCaptionSettings()
        controller.invalidateSubtitleResyncSession()
    }
}

/// Title and episode name/date for the player's Info panel, plus language for automatic track selection.
/// The overview remains carried by the route/session but is not published by the current Info presentation.
struct PlayerMeta: Equatable {
    var title: String?
    var episodeTitle: String?
    var episodeOverview: String?
    var airDate: Date?
    var originalLanguage: String?
    var preferredAudioLanguage: String?
    var preferredSubtitleLanguage: String?
    var hasExplicitSubtitlePreference = false
    var viewerLanguages: [String] = Locale.preferredLanguages
    /// Stable identity of what's playing, so per-title artefacts can be kept between plays.
    var contentKey: String?

    /// The languages the shared automatic track choice reads.
    var trackViewer: TrackAutoPick.Viewer {
        .init(preferredAudioLanguage: preferredAudioLanguage, subtitleLanguage: preferredSubtitleLanguage,
              subtitleIsExplicit: hasExplicitSubtitlePreference, interfaceLanguage: viewerLanguages.first ?? "en",
              originalLanguage: originalLanguage)
    }
}
