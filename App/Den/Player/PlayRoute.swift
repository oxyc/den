import DenKit
import Foundation

/// The player presentation (M2-04) — a ranked candidate list (CC-06 fallback) + an
/// optional resume position + title. Presented as a **fullScreenCover** (immersive,
/// over the tab bar), so it's `Identifiable` rather than a navigation value.
struct PlayRoute: Identifiable {
    let id = UUID()
    /// Correlates input, resolution, presentation and player lifecycle messages in device logs.
    var traceID: String?
    let candidates: [URL]
    var startAt: TimeInterval = 0
    var title: String?
    var year: Int?
    /// The title being played, so the player can resolve + auto-apply a preferred-language
    /// subtitle. Nil for the bundled sample / trailers.
    var mediaID: MediaIdentifier?
    /// The title whose content policy applies when it differs from `mediaID` — currently trailers, which must be
    /// checked without making the player record trailer progress against the feature itself.
    var contentPolicyID: MediaIdentifier?
    var policySubjectID: MediaIdentifier? { contentPolicyID ?? mediaID }
    /// Episode coords (when playing a series episode), so progress is saved per episode.
    var seasonNumber: Int?
    var episodeNumber: Int?
    /// The series (for episode plays) so Continue Watching can show its poster.
    var seriesItem: MediaItem?
    /// The episode's still image, for the Continue Watching episode card.
    var episodeStillPath: String?
    /// The playing stream's addon `bingeGroup` (when known), so the next episode's prefetch can lock
    /// onto the same pack/release for continuity (VX-08). Nil outside episode plays.
    var bingeGroup: String?
    /// True when this route was reached by seamless auto-advance (VX-08), so the player counts it toward
    /// the binge-fatigue limit; a manually-started play leaves it false and resets the streak.
    var isAutoAdvance = false
    /// Episode metadata carried by the play route. Name + air date feed the player title/Info panel;
    /// the overview remains route metadata but is not published by the current Info presentation.
    var episodeTitle: String?
    var episodeOverview: String?
    var airDate: Date?
    /// Per-candidate debrid proxyHeaders (V2-03) — sent with the stream request.
    var headers: [URL: [String: String]] = [:]
    /// Per-candidate human-readable label (the addon stream title) for the in-player source picker,
    /// keyed by URL. Empty for the bundled sample / trailers (single source, no picker).
    var streamLabels: [URL: String] = [:]
    /// Per-candidate structured metadata, keyed by URL, so the in-player picker shows the same badges
    /// as the Sources screen. Empty for the bundled sample / trailers.
    var streamMetadata: [URL: StreamMetadata] = [:]
    /// Per-candidate display copy and neutral availability controls, so the in-player picker shows the
    /// same availability tiers and release details as Sources.
    var streamPresentations: [URL: SourcePresentation] = [:]
    var streamControls: [URL: SourceControl] = [:]
    /// Neutral Hearth playback locators. URLs remain local candidate identities, never control endpoints.
    var hearthPlaybackSources: [URL: HearthPlaybackSource] = [:]
    var hearthPlaybackReadiness: [URL: SourceListReadiness] = [:]
    /// Opaque binge grouping echoed to Hearth across episode sessions.
    var hearthContinuityID: String?
    /// Stable pack/release identity per candidate, used after an in-player source change.
    var streamBingeGroups: [URL: String] = [:]
    /// The Play on TV request this route answers, when its sender reads results (den-spec play-results-v1). The player
    /// made for this route reports `playing` through it, and `failed` when it gives up or closes first.
    var results: PlayResultReporter?
    /// Namespaced addon video identity for non-TMDB addon playback (`content-identity-v1`).
    var addonVideo: AddonVideoIdentity?
    var addonExternalIdentities: [AddonContentIdentity] = []
    /// Live channels suppress resume seeking and progress/receipt persistence.
    var addonIsLive = false
    /// Subtitle tracks returned by Hearth `/read/subtitles` or source options for non-TMDB playback.
    var addonSubtitles: [HearthReadSubtitleTrack] = []
    /// The first candidate is the viewer's own: picked from the source list, or the release last played for this title.
    /// The player never moves off it because of its audio language; every other first candidate is an automatic pick.
    var firstSourceIsViewers = false
    /// Known title or episode runtime in seconds, so `PlaybackSession.firstPick()` can size bitrates against a
    /// proven link rate before candidate 0 opens instead of waiting for the asynchronous metadata task.
    var expectedRuntime: TimeInterval?

    static func runtimeSeconds(minutes: Int?) -> TimeInterval? {
        guard let minutes, minutes > 0 else { return nil }
        return TimeInterval(minutes * 60)
    }

    var logID: String { traceID ?? String(id.uuidString.prefix(8)) }

    /// Whether two requests address the exact same playback. UUID identity is intentionally unique for
    /// presentation, so input de-bouncing needs the stable media coordinates and resolved candidate list.
    func targetsSamePlayback(as other: PlayRoute) -> Bool {
        mediaID == other.mediaID && contentPolicyID == other.contentPolicyID
            && addonVideo == other.addonVideo && addonIsLive == other.addonIsLive
            && seasonNumber == other.seasonNumber && episodeNumber == other.episodeNumber
            && candidates == other.candidates
    }
}

/// Bundled sample media — placeholder sources until real streams arrive (Jellyfin
/// M2-05/06 · addons M3). Routed by extension (mp4 → AVPlayer, mkv → AetherEngine).
enum SampleMedia {
    static var mp4: URL? { Bundle.main.url(forResource: "sample", withExtension: "mp4") }
    static var mkv: URL? { Bundle.main.url(forResource: "sample", withExtension: "mkv") }
}
