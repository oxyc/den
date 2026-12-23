import Foundation

/// The automatic audio and subtitle choice, as both Apple players make it. Each app reads its engine's tracks
/// into the candidate shapes and performs the step; what to ask den-core's `audio_pick` and
/// `SubtitleSelectionPolicy`, and what their answers mean, is decided here once.
public enum TrackAutoPick {
    /// What the viewer and the title say about languages, for one play.
    public struct Viewer: Sendable, Equatable {
        public var preferredAudioLanguage: String?
        /// The subtitle language asked for; nil with `subtitleIsExplicit` is an explicit Off.
        public var subtitleLanguage: String?
        /// The viewer chose a subtitle language or Off, rather than leaving it automatic.
        public var subtitleIsExplicit: Bool
        /// The app's interface language: the language automatic subtitles are shown in.
        public var interfaceLanguage: String
        public var originalLanguage: String?

        public init(preferredAudioLanguage: String?, subtitleLanguage: String?, subtitleIsExplicit: Bool,
                    interfaceLanguage: String, originalLanguage: String?) {
            self.preferredAudioLanguage = preferredAudioLanguage
            self.subtitleLanguage = subtitleLanguage
            self.subtitleIsExplicit = subtitleIsExplicit
            self.interfaceLanguage = interfaceLanguage
            self.originalLanguage = originalLanguage
        }
    }

    /// The audio track to switch to: den-core's `audio_pick` with the language kept this session first, then the
    /// preferred one, else the title's original. nil when no language decided it, since a container's default or
    /// first track is the one the engine opened on and switching to it would only rebuild the pipeline.
    public static func audio(_ tracks: [TrackSelection.AudioCandidate], kept: String?,
                             viewer: Viewer) -> TrackSelection.AudioPick? {
        let wanted = [viewer.preferredAudioLanguage ?? viewer.originalLanguage].compactMap { $0 }
        guard let pick = TrackSelection.audioPick(tracks, kept: kept, wanted: wanted), pick.isLanguageChoice
        else { return nil }
        return pick
    }

    /// Whether an audio pick ends this load's auto-pick and becomes the kept language. An unlabelled pick does
    /// neither: a tagged match enumerated later still wins, and the next source is matched on its own tags.
    public static func settles(_ pick: TrackSelection.AudioPick) -> Bool {
        pick.reason != .unlabelled
    }

    /// The kept form of a track's language: canonical, and nil for an unlabelled track.
    public static func keptLanguage(_ language: String?) -> String? {
        let key = LanguageCatalog.canonical(language ?? "")
        return isLabelled(key) ? key : nil
    }

    /// What each load hands the engine for its first-frame audio pick: the language being heard first, then the
    /// session's preference order. A reload then opens on the kept language instead of switching to it afterwards.
    public static func audioLanguagesForLoad(kept: String?, preferred: [String]) -> [String] {
        guard let kept else { return preferred }
        return [kept] + preferred.filter { LanguageCatalog.canonical($0) != kept }
    }

    /// Whether the engine's report of its active audio track means the auto-pick must run again. A reload picks
    /// its own first-frame track, which on a file whose default track is a dub is not the one being heard. Nothing
    /// kept yet means nothing was decided.
    public static func audioReportNeedsRepick(reportedLanguage: String?, kept: String?) -> Bool {
        guard let kept else { return false }
        return LanguageCatalog.canonical(reportedLanguage ?? "") != kept
    }

    /// What to do with the subtitle inventory there is now. `activeAudioLanguage` is the language of the track
    /// playing; den-core takes an unlabelled one to be the title's original, which is what an untagged track most
    /// often is. `externalInventorySettled` says the add-on subtitle lookup for this source has finished. `filename`
    /// is the playing release's file name, which decides what an untagged own track is.
    public static func subtitle(viewer: Viewer, activeAudioLanguage: String?,
                                embedded: [SubtitleSelectionPolicy.Embedded],
                                external: [SubtitleSelectionPolicy.External],
                                externalInventorySettled: Bool, filename: String? = nil) -> SubtitleSelectionPolicy.Outcome {
        SubtitleSelectionPolicy.outcome(
            context: subtitleContext(viewer: viewer, activeAudioLanguage: activeAudioLanguage, filename: filename),
            embedded: embedded, external: external, externalInventorySettled: externalInventorySettled)
    }

    /// The own track an automatic download pick gives way to, once the file's tracks enumerate after it: a container
    /// whose tracks arrive late (a probe that failed, a re-demux) let the pick run over an empty inventory, and the
    /// download it chose would otherwise stand over the file's own track for the whole play. The index into
    /// `embedded`, or nil when the rule still names a download or nothing.
    public static func ownTrackOverAutomaticDownload(viewer: Viewer, activeAudioLanguage: String?,
                                                     embedded: [SubtitleSelectionPolicy.Embedded],
                                                     external: [SubtitleSelectionPolicy.External],
                                                     externalInventorySettled: Bool,
                                                     filename: String? = nil) -> Int? {
        guard !embedded.isEmpty,
              case .pick(.embedded(let index)) = subtitle(
                  viewer: viewer, activeAudioLanguage: activeAudioLanguage, embedded: embedded, external: external,
                  externalInventorySettled: externalInventorySettled, filename: filename)
        else { return nil }
        return index
    }

    public static func subtitleContext(viewer: Viewer, activeAudioLanguage: String?,
                                       filename: String? = nil) -> SubtitleSelectionPolicy.Context {
        .init(preferredLanguage: viewer.subtitleLanguage, isExplicit: viewer.subtitleIsExplicit,
              viewerLanguages: [viewer.interfaceLanguage], audioLanguage: activeAudioLanguage,
              originalLanguage: viewer.originalLanguage, filename: filename)
    }

    /// den-core's `audio_pick` reads an absent, empty or `und` tag as unlabelled; this matches it.
    private static func isLabelled(_ canonical: String) -> Bool {
        !canonical.isEmpty && canonical != "und"
    }
}
