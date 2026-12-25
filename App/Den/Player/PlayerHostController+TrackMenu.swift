import AVKit
import AetherEngine
import DenKit
import UIKit

/// The transport-bar track menu: builds the native audio / subtitle / stream-picker menus from the
/// engine's enumerated tracks and the addon subtitles, plus the label-formatting helpers that turn a
/// raw `TrackInfo` into the two-line rows the menu shows. Split out of `PlayerHostController` so the
/// controller file stays focused on the AVPlayerViewController lifecycle and engine wiring.
extension PlayerHostController {
    /// Trace the bounded track fields the engine enumerated. Container track names are arbitrary source text,
    /// so they never enter diagnostics; id, normalized language/codec and disposition bits retain the useful facts.
    func logTracks() {
        for track in engine.subtitleTracks {
            DenLog.shared.subtitle(.debug, .trackListed(Self.diagnosticTrack(track)))
        }
        for track in engine.audioTracks {
            let fields = "aud id=\(track.id) lang=\(track.language ?? "nil") codec=\(track.codec) "
                + "name=\(track.name) ch=\(track.channels) atmos=\(track.isAtmos) "
                + "commentary=\(track.isCommentary) default=\(track.isDefault)"
            DenLog.shared.debug(.player, fields)
        }
        logSubtitleInventory()
    }

    /// Metadata naming what kind of subtitles this release actually carries, through the same typed
    /// `DenLog` boundary as the per-track events so OSLog, the ring and the remote collector agree.
    private func logSubtitleInventory() {
        let embedded = engine.subtitleTracks
        guard !embedded.isEmpty else {
            // "Yet", because this runs on any track-count change and audio is enumerated first: the first
            // call lands before the subtitles exist, and a flat "no embedded tracks" there reads as a
            // verdict on a release that turned out to carry 31 of them.
            DenLog.shared.subtitle(.info, .inventory(trackCount: 0, bitmapCount: 0, codecs: []))
            return
        }
        let bitmaps = embedded.filter(Self.isBitmapSubtitle)
        let codecs = Set(embedded.map { $0.codec.lowercased() }).sorted().joined(separator: ",")
        // Whether the ONLY subtitles are pictures of text is the interesting case: they render, but
        // can't be restyled or resized, and an addon sidecar is the only way to get text instead.
        DenLog.shared.subtitle(.info, .inventory(
            trackCount: embedded.count, bitmapCount: bitmaps.count,
            codecs: codecs.split(separator: ",").map(String.init)))
        // What each track IS, not merely how many there are. A viewer seeing dialogue subtitled but not
        // narration is describing a forced track — and `isForced`, the one field that answers it, went only
        // to `os.Logger`, which the remote sink never receives.
        for track in embedded {
            DenLog.shared.subtitle(.info, .trackListed(Self.diagnosticTrack(track)))
        }
    }

    /// Populate the native transport-bar menu with the engine's audio + subtitle tracks and the stream
    /// picker. The AVPlayerViewController shows these alongside its built-in options button.
    /// Rebuilds only when what the menu shows changed (`TrackMenuInputs`): callers fire far more often
    /// than the tracks or selection move, and replacing the menu items is the expensive part.
    func refreshTrackMenu() {
        let inputs = trackMenuInputs()
        guard inputs != builtTrackMenuInputs else { return }
        builtTrackMenuInputs = inputs
        var groups: [UIMenuElement] = []
        if let audio = audioMenu() { groups.append(audio) }
        if let subtitles = subtitleMenu() { groups.append(subtitles) }
        // One-click escape to a smaller release when the current stream falls behind the link speed.
        if let title = inputs.smallerStreamTitle {
            groups.append(UIAction(title: title, image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
                self?.onSwitchToSmallerStream?()
            })
        }
        // Stream picker — opens a full-screen cover (no rounded container to clip the rows, so
        // the full release names can wrap).
        if streams.count > 1, onShowStreams != nil {
            groups.append(UIAction(title: "Streams", image: UIImage(systemName: "rectangle.stack")) { [weak self] _ in
                self?.onShowStreams?()
            })
        }
        // The handler is read when the row is chosen: SwiftUI hands the controller a fresh closure on
        // every update, and the menu must not be rebuilt just to hold the newest one.
        if inputs.offersSharePlay {
            groups.append(UIAction(title: "Watch Together", image: UIImage(systemName: "shareplay")) { [weak self] _ in
                self?.onStartSharePlay?()
            })
        }
        // Append the playback items (Play from Start / Next Episode) in the SAME assignment, so they sit
        // alongside the track menus instead of a second setter clobbering them.
        transportBarCustomMenuItems = groups + playbackMenuItems
    }

    /// The audio-track submenu (nil when the file has no audio tracks). Always shown when there are
    /// tracks so the language picker is in the same place regardless of how the file decodes. (AVKit's
    /// native audio menu lists tracks only for native-decoded content, so on those a duplicate is
    /// accepted for consistency.)
    private func audioMenu() -> UIMenu? {
        if let neutralTracks { return neutralAudioMenu(neutralTracks) }
        let audio = engine.audioTracks
        guard !audio.isEmpty else { return nil }
        let active = selectedAudioID ?? engine.activeAudioTrackIndex
        // Two-line rows like the subtitle menu: language on top, and what separates same-language
        // tracks (surround/codec/commentary) on the detail line.
        let rows = TrackMenuPresentation.audioRows(audio.map { Self.menuTrack($0, kind: .audio) }, locale: locale)
        let actions = audio.indices.map { i -> UIAction in
            let track = audio[i]
            let action = UIAction(title: rows[i].title, state: track.id == active ? .on : .off) { [weak self] _ in
                self?.pickAudioTrack(track)
                self?.refreshTrackMenu()
            }
            action.subtitle = rows[i].detail
            return action
        }
        // A manual A/V re-sync under the audio menu: reloads the demuxer at the current position to
        // re-lock audio to video (for the rare remux-path drift). A brief rebuffer, user-triggered.
        let resync = UIAction(title: PlayerResyncLocalization.text("Re-sync audio & video", locale: locale),
                              image: UIImage(systemName: "arrow.triangle.2.circlepath")) { [weak self] _ in
            self?.onAVResync?()
        }
        return UIMenu(title: "Audio Track", image: UIImage(systemName: "globe"),
                      children: [UIMenu(title: "", options: .displayInline, children: actions),
                                 UIMenu(title: "", options: .displayInline, children: [resync])])
    }

    /// The subtitle submenu (nil when nothing passes the language allow-list and no filtered track is active):
    /// an Off row, the embedded and OpenSubtitles sections, an optional re-sync, and the timing nudge.
    private func subtitleMenu() -> UIMenu? {
        if let neutralTracks, !neutralTracks.subtitles.isEmpty { return neutralSubtitleMenu(neutralTracks) }
        // Honour the user's subtitle-language allow-list (empty = show all).
        let preferredLanguage = meta.preferredSubtitleLanguage ?? meta.viewerLanguages.first
        let embedded = subtitleMenuTracks(preferredLanguage: preferredLanguage)
        let external = externalSubtitleMenuTracks(preferredLanguage: preferredLanguage)
        guard !embedded.isEmpty || !external.isEmpty else { return nil }
        // Each `.displayInline` submenu draws as a titled, separated section, so built-in and
        // OpenSubtitles tracks are visually distinct.
        var sections: [UIMenuElement] = []

        let off = UIAction(title: "Off", state: subtitleChoice == .off ? .on : .off) { [weak self] _ in
            self?.cancelSubtitleResync()
            self?.resetSubtitleDiagnostics()
            self?.engine.clearSubtitle()
            self?.subtitleChoice = .off
            self?.subtitleResyncOffset = 0
            self?.didAutoPickSubtitle = true   // the viewer decided; a late addon result must not override it
            self?.autoPickedSidecar = false
            self?.onSubtitleLanguageChange?(nil)
            self?.refreshTrackMenu()
        }
        sections.append(UIMenu(title: "", options: .displayInline, children: [off]))

        if !embedded.isEmpty {
            sections.append(UIMenu(title: "Built-in", options: .displayInline,
                                   children: embeddedSubtitleActions(embedded)))
        }
        if !external.isEmpty {
            sections.append(UIMenu(title: "OpenSubtitles", options: .displayInline,
                                   children: externalSubtitleActions(external)))
        }
        if let limit = subtitleSystemPlaybackLimit(embedded: embedded, external: external) {
            sections.append(limit)
        }

        // Tier 2 opt-in: re-sync the selected addon subtitle against the stream audio (alass runs
        // server-side). Only offered for an addon sub that isn't already an exact hash match.
        if case .external(let selectedID) = subtitleChoice,
           let sub = externalSubtitles.first(where: { $0.id == selectedID }),
           !sub.hashMatch, onResync != nil, subtitleResyncSource != nil {
            let resync = UIAction(title: PlayerResyncLocalization.text("Re-sync with audio", locale: locale),
                                  image: UIImage(systemName: "waveform")) { [weak self] _ in
                self?.startSubtitleResync(for: sub)
            }
            sections.append(UIMenu(title: "", options: .displayInline, children: [resync]))
        }

        if subtitleChoice != .off { sections.append(subtitleDelayMenu()) }
        return UIMenu(title: "Subtitles", image: UIImage(systemName: "captions.bubble"), children: sections)
    }

    private func neutralAudioMenu(_ tracks: HearthPlaybackTracks) -> UIMenu? {
        guard !tracks.audio.isEmpty else { return nil }
        let actions = tracks.audio.map { track in
            let action = UIAction(
                title: track.label,
                state: tracks.audioSelection.active == track.handle ? .on : .off
            ) { [weak self] _ in
                self?.onSelectNeutralAudio?(track.handle)
            }
            action.subtitle = track.language == "und" ? nil : track.language
            return action
        }
        let resync = UIAction(title: PlayerResyncLocalization.text("Re-sync audio & video", locale: locale),
                              image: UIImage(systemName: "arrow.triangle.2.circlepath")) { [weak self] _ in
            self?.onAVResync?()
        }
        return UIMenu(
            title: "Audio Track", image: UIImage(systemName: "globe"),
            children: [UIMenu(title: "", options: .displayInline, children: actions),
                       UIMenu(title: "", options: .displayInline, children: [resync])]
        )
    }

    /// A Hearth session's subtitle menu in the direct menu's shape (`TrackMenuPresentation.hearthSubtitleRows`): Off,
    /// the file's own tracks under Built-in, the downloads under OpenSubtitles, each row its language over its roles,
    /// then the timing nudge.
    private func neutralSubtitleMenu(_ tracks: HearthPlaybackTracks) -> UIMenu? {
        guard !tracks.subtitles.isEmpty else { return nil }
        let off = UIAction(title: "Off", state: tracks.subtitleSelection.active == nil ? .on : .off) { [weak self] _ in
            self?.onSelectNeutralSubtitle?(nil)
            self?.onSubtitleLanguageChange?(nil)
        }
        var sections: [UIMenuElement] = [UIMenu(title: "", options: .displayInline, children: [off])]
        let rows = TrackMenuPresentation.hearthSubtitleRows(
            tracks, engineTracks: engine.subtitleTracks.map { Self.menuTrack($0, kind: .subtitle) },
            shownLanguages: Array(allowedSubtitleLanguages), maximumPerLanguage: maxSubtitlesPerLanguage,
            preferredLanguage: meta.preferredSubtitleLanguage ?? meta.viewerLanguages.first, locale: locale)
        let active = tracks.subtitleSelection.active
        if !rows.builtIn.isEmpty {
            sections.append(UIMenu(title: "Built-in", options: .displayInline,
                                   children: rows.builtIn.map { neutralSubtitleAction($0, active: active) }))
        }
        if !rows.downloads.isEmpty {
            sections.append(UIMenu(title: "OpenSubtitles", options: .displayInline,
                                   children: rows.downloads.map { neutralSubtitleAction($0, active: active) }))
        }
        if active != nil { sections.append(subtitleDelayMenu()) }
        return UIMenu(title: "Subtitles", image: UIImage(systemName: "captions.bubble"), children: sections)
    }

    private func neutralSubtitleAction(_ entry: TrackMenuPresentation.HearthRow, active: String?) -> UIAction {
        let track = entry.track
        let action = UIAction(title: entry.row.title, state: active == track.handle ? .on : .off) { [weak self] _ in
            self?.onSelectNeutralSubtitle?(track.handle)
            if track.language != "und" {
                self?.onSubtitleLanguageChange?(track.language)
            }
        }
        action.subtitle = entry.row.detail
        return action
    }

    func setNeutralTracks(
        _ tracks: HearthPlaybackTracks?, onAudio: ((String) -> Void)?, onSubtitle: ((String?) -> Void)?,
        onEngineTracksUpdated: (() -> Void)? = nil
    ) {
        onSelectNeutralAudio = onAudio
        onSelectNeutralSubtitle = onSubtitle
        onNeutralEngineTracksUpdated = onEngineTracksUpdated
        guard neutralTracks != tracks else { return }
        neutralTracks = tracks
        refreshTrackMenu()
    }

    /// Built-in subtitle rows — two-line: language on top, the role that separates same-language
    /// tracks (Forced / SDH / Commentary) below.
    private func embeddedSubtitleActions(_ embedded: [TrackInfo]) -> [UIAction] {
        let rows = TrackMenuPresentation.subtitleRows(embedded.map { Self.menuTrack($0, kind: .subtitle) },
                                                      locale: locale)
        return embedded.indices.map { i -> UIAction in
            let track = embedded[i]
            let action = UIAction(title: rows[i].title,
                                  state: subtitleChoice == .embedded(track.id) ? .on : .off) { [weak self] _ in
                // Which track is ACTIVE was the one fact no log carried: every trace described the cues
                // that arrived without saying whose they were, so "I tried the other track and it's the
                // same" could not be checked against what the app actually switched to.
                DenLog.shared.subtitle(.info, .trackSelected(Self.diagnosticTrack(track)))
                self?.cancelSubtitleResync()
                self?.resetSubtitleDiagnostics()
                self?.engine.selectSubtitleTrack(index: track.id)
                self?.subtitleChoice = .embedded(track.id)
                self?.subtitleSelectionChangedAfterLoad = true
                self?.subtitleResyncOffset = 0
                self?.didAutoPickSubtitle = true
                self?.autoPickedSidecar = false
                self?.onSubtitleLanguageChange?(track.language)
                self?.refreshTrackMenu()
            }
            action.subtitle = rows[i].detail
            return action
        }
    }

    /// An engine track as the shared menu model reads it. `TrackInfo.id` stays the id, so rows map back by it.
    static func menuTrack(_ track: TrackInfo, kind: DenMediaTrack.Kind) -> DenMediaTrack {
        DenMediaTrack(id: track.id, kind: kind, label: track.name, languageCode: track.language, codec: track.codec,
                   isForced: track.isForced, isHearingImpaired: track.isHearingImpaired,
                   isCommentary: track.isCommentary, isDefault: track.isDefault,
                   isBitmapSubtitle: isBitmapSubtitle(track), isAtmos: track.isAtmos, channels: track.channels)
    }

    static func diagnosticTrack(_ track: TrackInfo) -> SubtitleDiagnosticEvent.Track {
        .init(id: track.id, language: track.language, codec: track.codec,
              isForced: track.isForced, isHearingImpaired: track.isHearingImpaired,
              isCommentary: track.isCommentary, isDefault: track.isDefault)
    }

    /// Addon (OpenSubtitles) subtitle rows — always text sidecars, so they render cleanly.
    private func externalSubtitleActions(_ external: [PlayerHost.ExternalSub]) -> [UIAction] {
        let labels = TrackMenuPresentation.externalTitles(languages: external.map(\.language), locale: locale)
        return zip(external, labels).map { sub, label -> UIAction in
            let action = UIAction(title: label,
                                  state: subtitleChoice == .external(sub.id) ? .on : .off) { [weak self] _ in
                self?.beginSidecarSelection(sub)
                self?.didAutoPickSubtitle = true
                self?.autoPickedSidecar = false
                self?.onSubtitleLanguageChange?(sub.language)
            }
            // Detail line: exact match / release / trusted / downloads / auto-translated.
            action.subtitle = Self.externalDetail(sub)
            return action
        }
    }

    private func languageAllowed(_ language: String?) -> Bool {
        SubtitleTrackVisibilityPolicy.allows(
            language: language, shownLanguages: Array(allowedSubtitleLanguages)
        )
    }

    /// Which subtitle track to pick when several share the viewer's language.
    ///
    /// File order is not a preference. A Blu-ray remux conventionally lists `English (Forced)` first, so
    /// taking the first match auto-selected a signs-only track: foreign dialogue captioned, everything
    /// else silent. The audio side has ranked its candidates all along; this is the same idea, and the
    /// flags it reads were already being logged one line below the pick that ignored them.
    ///
    /// A full track wins. SDH is a full transcript plus sound descriptions, so it is a fine fallback and
    /// a poor default; forced and commentary are last, being deliberately partial.
    static func subtitleTier(_ track: TrackInfo, dub: Bool = false) -> Int {
        TrackSelection.subtitleTier(
            isForced: track.isForced, isHearingImpaired: track.isHearingImpaired, dub: dub
        )
    }

    static func subtitleRank(_ track: TrackInfo, dub: Bool = false) -> Int {
        TrackSelection.subtitleRank(
            isForced: track.isForced, isHearingImpaired: track.isHearingImpaired,
            isCommentary: track.isCommentary, isBitmap: isBitmapSubtitle(track),
            isDefault: track.isDefault, dub: dub
        )
    }

    /// Whether a subtitle track is a bitmap rather than text — the shared rule, which the automatic pick reads too.
    static func isBitmapSubtitle(_ track: TrackInfo) -> Bool {
        TrackMenuPresentation.isBitmapSubtitle(codec: track.codec)
    }

    /// Secondary line under a subtitle row: why it's the pick / how it fits the stream. Nil when the
    /// addon supplied no detail (a generic addon), so those rows stay bare.
    static func externalDetail(_ sub: PlayerHost.ExternalSub) -> String? {
        var parts: [String] = []
        if sub.hashMatch { parts.append("✓ Exact match") }
        if let r = releaseSummary(sub.release) { parts.append(r) } else if sub.hd { parts.append("HD") }
        if sub.trusted { parts.append("Trusted") }
        if sub.downloads > 0 { parts.append("\(compactCount(sub.downloads)) downloads") }
        if sub.machineTranslated { parts.append("Auto-translated") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A compact resolution/source summary from a release string, e.g. "1080p BluRay".
    private static func releaseSummary(_ release: String?) -> String? {
        guard let release else { return nil }
        let lower = release.lowercased()
        var out: [String] = []
        for res in ["2160p", "1080p", "720p", "480p"] where lower.contains(res) { out.append(res); break }
        for (needle, label) in [("remux", "REMUX"), ("bluray", "BluRay"), ("blu-ray", "BluRay"),
                                ("web-dl", "WEB-DL"), ("webdl", "WEB-DL"), ("webrip", "WEBRip"),
                                ("web", "WEB"), ("hdtv", "HDTV"), ("dvdrip", "DVDRip")]
        where lower.contains(needle) { out.append(label); break }
        return out.isEmpty ? nil : out.joined(separator: " ")
    }

    /// 12345 → "12k", 900 → "900".
    private static func compactCount(_ n: Int) -> String {
        n >= 1000 ? "\(n / 1000)k" : "\(n)"
    }
}
