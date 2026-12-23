import AVKit
import AetherEngine
import DenKit
import UIKit

/// Automatic track selection — which subtitle and which audio track to start on. Split from
/// `PlayerHostController` so that file stays about hosting the transport, and this stays about the one
/// question these share: what the viewer asked for versus what this file actually carries. The members it
/// reaches are internal rather than private for exactly that split.
extension PlayerHostController {
    /// Auto-select a subtitle matching the preferred language — the file's own track if it has one, else
    /// an addon (OpenSubtitles) sidecar. Retries as tracks enumerate and as addon results arrive; one-shot.
    ///
    /// Both kinds are picked HERE, together, because the engine treats them as mutually exclusive: selecting
    /// a sidecar cancels the embedded reader and vice versa. Picking them in two places — as this once did,
    /// with the external half applied straight to the engine from the view — meant whichever resolved last
    /// silently replaced the other, while `subtitleChoice` (what the menu ticks, and what the re-sync
    /// affordance keys off) only ever tracked the embedded half. That is how the menu came to show English
    /// selected with nothing on screen: a sidecar had replaced the embedded track and then failed to decode,
    /// and only re-picking by hand put it right.
    ///
    /// Embedded wins an equal-quality tie: it needs no network, is already in sync with the file, and can't
    /// 404. Audio context can change quality — a forced track is right for a dub and wrong otherwise.
    func autoPickSubtitleIfNeeded() {
        guard neutralTracks?.subtitles.isEmpty != false, !didAutoPickSubtitle, subtitleChoice == .off else { return }
        // Only once the new session is actually running, as the audio pick already requires. A source
        // switch clears the latch while the engine is stopped and the next file is mid-load, and the track
        // list momentarily empties — which looks exactly like "this file has no matching track", so a stale
        // addon sidecar was applied to a stopped engine and latched, leaving the new file's own track
        // unconsidered until the six-second verification rescued it.
        guard case .playing = engine.state else { return }
        let activeAudio = engine.audioTracks.first { $0.id == engine.activeAudioTrackIndex }?.language
        let outcome = TrackAutoPick.subtitle(
            viewer: meta.trackViewer, activeAudioLanguage: activeAudio,
            embedded: engine.subtitleTracks.map(Self.selectionCandidate),
            external: externalSubtitles.map(Self.selectionCandidate),
            externalInventorySettled: externalInventorySettled, filename: currentStreamFilename)
        let choice: SubtitleSelectionPolicy.Choice
        switch outcome {
        case .pick(let picked): choice = picked
        case .pending: return
        case .settled:
            didAutoPickSubtitle = true
            return
        }
        switch choice {
        case .embedded(let index):
            selectAutoPickedEmbedded(engine.subtitleTracks[index])
        case .external(let index):
            let sub = externalSubtitles[index]
            let language = LanguageCatalog.canonical(sub.language)
            let dub = Self.isDub(audioLanguage: activeAudio, originalLanguage: meta.originalLanguage,
                                 subtitleLanguage: language)
            beginSidecarSelection(sub, candidates: rankedExternalSubtitles(language: language, dub: dub))
            didAutoPickSubtitle = true
            autoPickedSidecar = true
        }
    }

    /// The file's own tracks enumerated after the automatic pick chose a download (a first open that failed, so the
    /// pick ran over no own tracks, and a re-demux that then found them). The rule is asked again with the full
    /// inventory, and an own track it now names replaces the download. A viewer's own choice is never revisited.
    func reconsiderAutomaticSidecar() {
        guard autoPickedSidecar, case .external = subtitleChoice else {
            automaticSidecarNeedsReview = false
            return
        }
        guard case .playing = engine.state else { return }
        automaticSidecarNeedsReview = false
        let activeAudio = engine.audioTracks.first { $0.id == engine.activeAudioTrackIndex }?.language
        guard let index = TrackAutoPick.ownTrackOverAutomaticDownload(
            viewer: meta.trackViewer, activeAudioLanguage: activeAudio,
            embedded: engine.subtitleTracks.map(Self.selectionCandidate),
            external: externalSubtitles.map(Self.selectionCandidate),
            externalInventorySettled: externalInventorySettled, filename: currentStreamFilename)
        else { return }
        autoSidecarAppliedAt = nil
        sidecarFallbacks = []
        sparseSidecarFallbacks = []
        (sidecarEverProducedCues, sidecarReloadAttempted, currentSidecarURL) = (false, false, nil)
        selectAutoPickedEmbedded(engine.subtitleTracks[index])
    }

    private func selectAutoPickedEmbedded(_ match: TrackInfo) {
        DenLog.shared.subtitle(.info, .trackAutoPicked(Self.diagnosticTrack(match)))
        cancelSubtitleResync()
        resetSubtitleDiagnostics()
        engine.selectSubtitleTrack(index: match.id)
        subtitleChoice = .embedded(match.id)
        subtitleResyncOffset = 0
        didAutoPickSubtitle = true
        autoPickedSidecar = false
        refreshTrackMenu()
    }

    /// The playing release's file name, from its addon's `behaviorHints.filename`.
    var currentStreamFilename: String? {
        streams.first { $0.id == currentStreamID }?.metadata.filename
    }

    private static func selectionCandidate(_ track: TrackInfo) -> SubtitleSelectionPolicy.Embedded {
        .init(language: track.language, isForced: track.isForced, isHearingImpaired: track.isHearingImpaired,
              isCommentary: track.isCommentary, isBitmap: isBitmapSubtitle(track), isDefault: track.isDefault)
    }

    private static func selectionCandidate(_ sub: PlayerHost.ExternalSub) -> SubtitleSelectionPolicy.External {
        .init(language: sub.language, isPartial: sub.isPartial, hashMatch: sub.hashMatch)
    }

    private func rankedExternalSubtitles(language: String, dub: Bool) -> [PlayerHost.ExternalSub] {
        externalSubtitles.enumerated()
            .filter { LanguageCatalog.canonical($0.element.language) == language && (dub || !$0.element.isPartial) }
            .sorted {
                let lhs = Self.externalSubtitleRank($0.element, dub: dub)
                let rhs = Self.externalSubtitleRank($1.element, dub: dub)
                return lhs == rhs ? $0.offset < $1.offset : lhs > rhs
            }
            .map(\.element)
    }

    /// Select an addon sidecar and arm the same strict→next→sparse recovery for automatic and manual picks.
    func beginSidecarSelection(_ sub: PlayerHost.ExternalSub,
                               candidates: [PlayerHost.ExternalSub]? = nil) {
        cancelSubtitleResync()
        let language = LanguageCatalog.canonical(sub.language)
        let activeAudio = engine.audioTracks.first { $0.id == engine.activeAudioTrackIndex }?.language
        let dub = Self.isDub(audioLanguage: activeAudio, originalLanguage: meta.originalLanguage,
                             subtitleLanguage: language)
        let ordered = candidates ?? externalSubtitles.filter {
            LanguageCatalog.canonical($0.language) == language && (dub || !$0.isPartial)
        }
        sidecarFallbacks = ordered.filter { $0.id != sub.id }
        sparseSidecarFallbacks = ordered
        applySidecar(sub)
    }

    private func applySidecar(_ sub: PlayerHost.ExternalSub, sparse: Bool = false) {
        let url = sparse ? Self.sparseFallbackURL(sub.url) : sub.url
        resetSubtitleDiagnostics()
        engine.selectRoutedSidecar(url: url)
        currentSidecarURL = url
        subtitleChoice = .external(sub.id)
        subtitleResyncOffset = sub.resyncedOffset ?? 0
        updateSubtitleTimingIndicator()
        sidecarEverProducedCues = false
        sidecarReloadAttempted = false
        autoSidecarAppliedAt = Date()
        refreshTrackMenu()
    }

    /// Re-request the exact URL (`currentSidecarURL`) an established pick was already showing — a
    /// recovery from an engine-internal reload, not a new candidate, so unlike `applySidecar` this
    /// leaves `subtitleChoice`/`sidecarEverProducedCues`/`sidecarReloadAttempted` alone;
    /// `verifyAutoSidecar` manages those around the call. Reloading the TRACKED url rather than
    /// recomputing from `sub.url` is what makes this reload the RESYNCED file after a successful
    /// "Re-sync with audio" (`applyResyncedSidecar` updates `currentSidecarURL` too), not the
    /// pre-resync one. Internal rather than private so a test can call it directly without a live
    /// engine's `subtitleCues` ever going empty.
    func reloadCurrentSidecar(_ sub: PlayerHost.ExternalSub) {
        let url = currentSidecarURL ?? sub.url
        DenLog.shared.subtitle(.info, .sidecarRecovery(.reloadSameFile))
        resetSubtitleDiagnostics()
        engine.selectRoutedSidecar(url: url)
        autoSidecarAppliedAt = Date()
        refreshTrackMenu()
    }

    /// Called back once a Tier-2 resync (`PlayerView.resyncSubtitle`) settles — `url` non-nil on
    /// success (the resynced, possibly-sparse-rescued URL to route), `nil` on failure, in which case
    /// the current sidecar is left exactly as it was (the toast already explained why). The viewer's
    /// choice of TRACK never changes here — only which URL that track is served from — so
    /// `subtitleChoice` is untouched; `currentSidecarURL` becomes the resynced URL, and the
    /// established/retry bookkeeping resets as though this were a fresh pick of the SAME track, so a
    /// later engine-internal reload (`verifyAutoSidecar`) reloads the RESYNCED file, not the
    /// pre-resync one. Ignored if the menu moved on to a different track while the resync was in
    /// flight (`sub.id` no longer matches `subtitleChoice`) — a stale result must not reroute the
    /// NEW pick.
    func applyResyncedSidecar(_ result: PlayerHost.ResyncedSubtitle?, for sub: PlayerHost.ExternalSub) {
        guard let result, subtitleChoice == .external(sub.id) else { return }
        resetSubtitleDiagnostics()
        engine.selectRoutedSidecar(url: result.url)
        currentSidecarURL = result.url
        // The returned file is aligned to the stream's audio, so any manual correction belonged to
        // the pre-resync timings. Keeping (say) -5s here applied that correction a second time and
        // made a successful resync look wrong. A failed/stale callback never reaches this point, so
        // it leaves the viewer's manual offset intact.
        subtitleDelay = 0
        subtitleResyncOffset = result.offset ?? 0
        updateSubtitleTimingIndicator()
        sidecarEverProducedCues = false
        sidecarReloadAttempted = false
        autoSidecarAppliedAt = Date()
        refreshTrackMenu()
    }

    /// What `verifyAutoSidecar` should do about the active external pick, as a pure function of its
    /// inputs — split out so the decision (easy to get subtly wrong: six booleans/timestamps feeding
    /// one choice) is testable without a live `AetherEngine` or a real network fetch.
    enum SidecarVerifyAction: Equatable {
        /// Cues are present: nothing to react to. Caller latches `sidecarEverProducedCues` and disarms.
        case latchEstablished
        /// Still mid-fetch/decode, or cues are empty but the grace window hasn't elapsed yet.
        case wait
        /// An ALREADY-WORKING pick went quiet (an engine-internal reload: health auto-resync, the
        /// manual "Re-sync audio & video", an audio-track switch, a disc reopen) — reload the exact
        /// same file, never the ranked candidate list, so the viewer's choice in the menu survives it.
        case reloadSameFile
        /// Never produced a cue at all — try the next strict, then sparse, candidate.
        case tryNextFallback
        case trySparseFallback
        /// Exhausted every option (a pick that never worked, or an established one whose own retry
        /// also came up empty) — fall back to an embedded track or Off.
        case giveUp
    }

    /// Grouped rather than nine positional parameters (SwiftLint's `function_parameter_count`) — also
    /// reads better at the one call site, where every field is named anyway.
    struct SidecarVerifyInputs {
        var cuesEmpty: Bool
        var isLoadingSubtitles: Bool
        var appliedAt: Date?
        var now: Date
        var verifyDelay: TimeInterval
        var everProducedCues: Bool
        var reloadAttempted: Bool
        var hasStrictFallback: Bool
        var hasSparseFallback: Bool
    }

    static func sidecarVerifyAction(_ i: SidecarVerifyInputs) -> SidecarVerifyAction {
        guard i.cuesEmpty else { return .latchEstablished }
        guard !i.isLoadingSubtitles, let appliedAt = i.appliedAt, i.now.timeIntervalSince(appliedAt) > i.verifyDelay
        else { return .wait }
        if i.everProducedCues { return i.reloadAttempted ? .giveUp : .reloadSameFile }
        if i.hasStrictFallback { return .tryNextFallback }
        if i.hasSparseFallback { return .trySparseFallback }
        return .giveUp
    }

    /// A sidecar that produced no cues is indistinguishable from no subtitles at all — an expired addon
    /// URL, a 404, an encoding the decoder rejected. Since it also displaced any embedded track, failing
    /// quietly leaves the viewer with nothing while the menu insists a subtitle is on. Give it a few
    /// seconds, then fall back to the file's own track if there is one, or to Off so the menu is honest —
    /// but ONLY for a pick that never worked; see `sidecarVerifyAction`/`SidecarVerifyAction.reloadSameFile`
    /// for why an already-established pick going quiet is handled differently (VX-16).
    func verifyAutoSidecar() {
        guard case .external(let id) = subtitleChoice, let sub = externalSubtitles.first(where: { $0.id == id })
        else { return }
        let cuesEmpty = engine.subtitleCues.isEmpty
        // Arm a fresh window the first tick cues are found empty; keep it once set so the grace is
        // measured from when emptiness started, not re-measured every tick.
        if cuesEmpty, autoSidecarAppliedAt == nil { autoSidecarAppliedAt = Date() }
        let action = Self.sidecarVerifyAction(.init(
            cuesEmpty: cuesEmpty, isLoadingSubtitles: engine.isLoadingSubtitles, appliedAt: autoSidecarAppliedAt,
            now: Date(), verifyDelay: Self.sidecarVerifyDelay, everProducedCues: sidecarEverProducedCues,
            reloadAttempted: sidecarReloadAttempted, hasStrictFallback: !sidecarFallbacks.isEmpty,
            hasSparseFallback: !sparseSidecarFallbacks.isEmpty))
        switch action {
        case .latchEstablished:
            sidecarEverProducedCues = true
            sidecarReloadAttempted = false
            autoSidecarAppliedAt = nil
            sidecarFallbacks = []
            sparseSidecarFallbacks = []
        case .wait:
            break
        case .reloadSameFile:
            autoSidecarAppliedAt = nil
            // A plain reload of the SAME sub, never `applySidecar` — that resets the bookkeeping as
            // though a fresh candidate had been picked, which would hide a second consecutive failure
            // of this exact file instead of escalating past it.
            sidecarReloadAttempted = true
            reloadCurrentSidecar(sub)
        case .tryNextFallback:
            autoSidecarAppliedAt = nil
            DenLog.shared.subtitle(.info, .sidecarRecovery(.strictFallback))
            applySidecar(sidecarFallbacks.removeFirst())
        case .trySparseFallback:
            autoSidecarAppliedAt = nil
            DenLog.shared.subtitle(.info, .sidecarRecovery(.sparseFallback))
            applySidecar(sparseSidecarFallbacks.removeFirst(), sparse: true)
        case .giveUp:
            autoSidecarAppliedAt = nil
            sidecarEverProducedCues = false
            reactToDeadEstablishedSidecar()
        }
    }

    /// Every advertised URL failed in strict and sparse form (never worked at all), or a previously
    /// WORKING sidecar died and its one same-file retry didn't bring it back. Remove those phantom
    /// rows for this session before falling back, so the picker no longer promises a language it
    /// cannot play.
    /// Internal so the fallback's diagnostic reset can be tested without waiting on a live engine fetch.
    func reactToDeadEstablishedSidecar() {
        cancelSubtitleResync()
        let key = subtitleChoice.externalLanguage(in: externalSubtitles)
        if let key {
            let failed = externalSubtitles.filter { LanguageCatalog.canonical($0.language) == key }.map(\.url)
            unavailableExternalSubtitleURLs.formUnion(failed)
            externalSubtitles.removeAll { LanguageCatalog.canonical($0.language) == key }
        }
        let activeAudio = engine.audioTracks.first { $0.id == engine.activeAudioTrackIndex }?.language
        let dub = key.map { Self.isDub(audioLanguage: activeAudio, originalLanguage: meta.originalLanguage,
                                      subtitleLanguage: $0) } ?? false
        if let key, let match = (engine.subtitleTracks
            .filter { LanguageCatalog.canonical($0.language ?? "") == key && (dub || !$0.isForced) }
            .max(by: { Self.subtitleRank($0, dub: dub) < Self.subtitleRank($1, dub: dub) })) {
            DenLog.shared.subtitle(.info, .sidecarRecovery(.embeddedFallback))
            resetSubtitleDiagnostics()
            engine.selectSubtitleTrack(index: match.id)
            subtitleChoice = .embedded(match.id)
            subtitleResyncOffset = 0
        } else {
            DenLog.shared.subtitle(.info, .sidecarRecovery(.turnedOff))
            resetSubtitleDiagnostics()
            engine.clearSubtitle()
            subtitleChoice = .off
            subtitleResyncOffset = 0
        }
        refreshTrackMenu()
    }

    static func isDub(audioLanguage: String?, originalLanguage: String?, subtitleLanguage: String) -> Bool {
        SubtitleSelectionPolicy.isDub(
            audioLanguage: audioLanguage, originalLanguage: originalLanguage, subtitleLanguage: subtitleLanguage
        )
    }

    static func sparseFallbackURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "sparse" }
        items.append(URLQueryItem(name: "sparse", value: "1"))
        components.queryItems = items
        return components.url ?? url
    }

    static func externalSubtitleTier(_ sub: PlayerHost.ExternalSub, dub: Bool) -> Int {
        TrackSelection.externalSubtitleTier(isPartial: sub.isPartial, dub: dub)
    }

    private static func externalSubtitleRank(_ sub: PlayerHost.ExternalSub, dub: Bool) -> Int {
        TrackSelection.externalSubtitleRank(isPartial: sub.isPartial, hashMatch: sub.hashMatch, dub: dub)
    }

    /// The engine published which audio track it plays. That is the truth the menu shows: a selection of ours
    /// only stands in until the engine reports one, so a reload can never leave the menu ticking a track that
    /// stopped playing.
    func audioTrackReported(_ index: Int?) {
        guard neutralTracks == nil else { return }
        guard let index else { return }   // a stopped engine reports nil; the next load reports again
        if subtitleResyncRequest?.audioStreamIndex != index { cancelSubtitleResync() }
        let language = engine.audioTracks.first { $0.id == index }?.language
        // Every reload of a source — "Start from the beginning", a stall reload, a fallback — is a fresh engine load
        // that picks its own first-frame track; a report in another language than the kept one is such a reload.
        if TrackAutoPick.audioReportNeedsRepick(reportedLanguage: language, kept: keptAudioLanguage) {
            DenLog.shared.info(.player, "audio: engine is on \(language ?? "an unlabelled track"), "
                               + "restoring \(keptAudioLanguage ?? "?")")
            didAutoPickAudio = false
        }
        selectedAudioID = nil
        refreshTrackMenu()
        autoPickAudioIfNeeded()
    }

    /// The viewer picked an audio track in the menu: switch to it and keep its language for later reloads.
    func pickAudioTrack(_ track: TrackInfo) {
        if audibleAudioStreamIndex != track.id { cancelSubtitleResync() }
        engine.selectAudioTrack(index: track.id)
        selectedAudioID = track.id
        keepAudioLanguage(track.language)
        // The viewer's own pick ends this load's auto-pick, which an unlabelled pick leaves open for later tracks.
        didAutoPickAudio = true
    }

    /// Record the language now being heard, here and in the model, which hands it to the engine on the
    /// next load so a reload opens on it rather than switching to it afterwards.
    func keepAudioLanguage(_ language: String?) {
        let key = TrackAutoPick.keptLanguage(language)
        guard key != keptAudioLanguage else { return }
        keptAudioLanguage = key
        onAudioLanguageChange?(key)
    }

    /// Once tracks are enumerated, select the track den-core's `audio_pick` names (the rule Hearth picks with too):
    /// the language already being heard this session, else the preferred audio language (or, when that's
    /// "Original", the title's original language) — its best main track — else an unlabelled track over one in a
    /// language nobody asked for. One-shot per load once a language matches.
    func autoPickAudioIfNeeded() {
        guard neutralTracks == nil else { return }
        // Retry on each track-count change until we actually match — the engine enumerates tracks
        // incrementally, so marking done on the first (partial) list would miss later tracks.
        guard !didAutoPickAudio else { return }
        // Only once playback is stable — switching audio during buffering makes the engine
        // rebuffer, which cascades into stream-skipping. Picking after the engine has settled on
        // its default also means our selection sticks instead of being clobbered.
        guard case .playing = engine.state else { return }
        let tracks = engine.audioTracks
        guard tracks.count > 1 else { return }
        guard let pick = TrackAutoPick.audio(tracks.map(Self.audioCandidate), kept: keptAudioLanguage,
                                             viewer: meta.trackViewer) else { return }
        let match = tracks[pick.index]
        if TrackAutoPick.settles(pick) {
            didAutoPickAudio = true
            keepAudioLanguage(match.language)
        }
        guard engine.activeAudioTrackIndex != match.id else { return }   // already on it
        // Switching audio rebuilds the ENGINE PIPELINE — a full teardown, reopen and re-probe of the
        // remote source, seconds into playback, which the stall watchdog sees as a frozen picture. The
        // engine was already given the preferred language at load and picks a first-frame track from it;
        // it just picks the FIRST match where this ranks them (surround main mix over stereo downmix,
        // never a commentary), so on a file with one track per language they agree and nothing is rebuilt.
        if audibleAudioStreamIndex != match.id { cancelSubtitleResync() }
        engine.selectAudioTrack(index: match.id)
        selectedAudioID = match.id
    }

    static func audioCandidate(_ track: TrackInfo) -> TrackSelection.AudioCandidate {
        .init(language: track.language, isDefault: track.isDefault, isCommentary: track.isCommentary,
              channels: track.channels, isAtmos: track.isAtmos)
    }
}

private extension PlayerHostController.SubtitleChoice {
    func externalLanguage(in subtitles: [PlayerHost.ExternalSub]) -> String? {
        guard case .external(let id) = self,
              let language = subtitles.first(where: { $0.id == id })?.language else { return nil }
        return LanguageCatalog.canonical(language)
    }
}
