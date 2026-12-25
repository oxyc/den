import DenKit
import SwiftUI
// swiftlint:disable file_length

private struct ExternalSubtitleResult {
    let streamID: Int
    let subtitles: [PlayerHost.ExternalSub]
}

/// Runtime profile language is independent of the device language. Select its bundle explicitly: on current
/// tvOS, `String(localized:locale:)` can still resolve through the process-preferred localization in tests and
/// after an in-app profile switch.
enum PlayerResyncLocalization {
    static func text(_ key: String, locale: Locale) -> String {
        let language = locale.language.languageCode?.identifier ?? locale.identifier
        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return key }
        return bundle.localizedString(forKey: key, value: key, table: "Localizable")
    }

    static func format(_ key: String, locale: Locale, _ argument: CVarArg) -> String {
        String(format: text(key, locale: locale), locale: locale, arguments: [argument])
    }

    static func subtitleFailure(_ reason: PlayerHost.SubtitleResyncFailureReason, locale: Locale) -> String {
        switch reason {
        case .invalidSubtitleURL: text("invalid subtitle URL", locale: locale)
        case .network: text("network error", locale: locale)
        case .alignment: text("subtitle alignment failed", locale: locale)
        case .referenceUnavailable: text("reference subtitle unavailable", locale: locale)
        case .serviceUnavailable: text("re-sync service unavailable", locale: locale)
        case .http(let status): format("server error (HTTP %lld)", locale: locale, Int64(status))
        case .service: text("re-sync service error", locale: locale)
        }
    }
}

/// Meaning is retained independently of presentation language so an already-visible notice can follow a live
/// profile-language replacement without restarting media work or weakening the operation's ownership fences.
enum PlayerResyncNotice: Equatable {
    case audioVideoProgress
    case audioVideoSucceeded
    case audioVideoTransientFailure
    case subtitleProgress
    case subtitleSucceeded(Double?)
    case subtitleFailed(PlayerHost.SubtitleResyncFailureReason)

    func message(locale: Locale) -> String {
        switch self {
        case .audioVideoProgress:
            PlayerResyncLocalization.text("Re-syncing audio & video…", locale: locale)
        case .audioVideoSucceeded:
            PlayerResyncLocalization.text("Audio & video re-synced", locale: locale)
        case .audioVideoTransientFailure:
            PlayerResyncLocalization.text("Couldn’t re-sync audio & video. Try again.", locale: locale)
        case .subtitleProgress:
            PlayerResyncLocalization.text("Re-syncing subtitles with audio…", locale: locale)
        case .subtitleSucceeded(let offset):
            offset.map {
                PlayerResyncLocalization.format("Subtitles re-synced · %+.1fs", locale: locale, $0)
            } ?? PlayerResyncLocalization.text("Subtitles re-synced", locale: locale)
        case .subtitleFailed(let reason):
            PlayerResyncLocalization.format(
                "Re-sync failed: %@", locale: locale,
                PlayerResyncLocalization.subtitleFailure(reason, locale: locale)
            )
        }
    }
}

/// The player screen (M2-04): AetherEngine video behind the native tvOS transport
/// (`PlayerHost` / `AVPlayerViewController`). Auto-fallback + error taxonomy come from
/// `PlayerModel` (CC-06).
struct PlayerView: View { // swiftlint:disable:this type_body_length
    let candidates: [URL]
    var startAt: TimeInterval = 0
    var playTraceID: String = "untracked"
    /// The route this player was presented for, so tearing down clears that route and no other.
    var routeID: UUID?
    var title: String?
    var year: Int?
    var mediaID: MediaIdentifier?
    var seasonNumber: Int?
    var episodeNumber: Int?
    var seriesItem: MediaItem?
    var episodeStillPath: String?
    var bingeGroup: String?
    var episodeTitle: String?
    var episodeOverview: String?
    var airDate: Date?
    var headers: [URL: [String: String]] = [:]
    var streamLabels: [URL: String] = [:]
    var streamMetadata: [URL: StreamMetadata] = [:]
    var streamPresentations: [URL: SourcePresentation] = [:]
    var streamControls: [URL: SourceControl] = [:]
    var hearthPlaybackSources: [URL: HearthPlaybackSource] = [:]
    var hearthPlaybackReadiness: [URL: SourceListReadiness] = [:]
    var hearthContinuityID: String?
    var streamBingeGroups: [URL: String] = [:]
    /// The Play on TV request this player answers (`PlayRoute.results`).
    var playResults: PlayResultReporter?
    /// Namespaced addon video identity (`content-identity-v1`) when playing non-TMDB addon content.
    var addonVideo: AddonVideoIdentity?
    var addonIsLive = false
    var addonSubtitles: [HearthReadSubtitleTrack] = []
    /// `PlayRoute.firstSourceIsViewers`.
    var firstSourceIsViewers = false
    /// `PlayRoute.expectedRuntime`.
    var expectedRuntime: TimeInterval?

    private var effectiveHearthContinuityID: String? {
        guard seasonNumber != nil, !hearthPlaybackSources.isEmpty else { return nil }
        return hearthContinuityID ?? routeID.map { "apple-\($0.uuidString.lowercased())" }
    }

    // Internal, not private: the wait screen lives in PlayerView+Preparing and leaves the player.
    @Environment(\.dismiss) var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) var locale
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @FocusState var readAheadFocused: Bool   // the resume-wait button must take focus from UIKit
    @Environment(AppModel.self) var app
    @Environment(Router.self) var router
    @State var model: PlayerModel?
    /// Retained for exactly the playback lifetime; dropping it removes Den from the system Now Playing surface.
    @State var mediaSession: PlaybackMediaSession?
    @State var pictureInPictureActive = false
    /// The profile session that started this play; set once on appear so every progress write goes to it.
    @State var progressTarget: PlaybackProgressTarget?
    /// Session-scoped neutral addon playback activity emitter pinned to `progressTarget`.
    @State var activitySession: AddonPlaybackActivitySession?
    /// Captured once so retained teardown callbacks cannot create a newer final position.
    @State var finalProgressReceipt: DismissedPlaybackReceipt?
    /// Whether a play the same profile began on another device since this one started should pause it.
    @State var remotePause: RemotePlayPause?
    /// Prefetches + locks the next episode at the halfway mark, so a natural end auto-advances (VX-08).
    /// Nil for movies / non-episode plays. Internal: the natural end lives in PlayerView+StillWatching.
    @State var binge: BingeCoordinator?
    /// Owns the manual/natural on-demand lookup independently of the SwiftUI callback that started it. Closing the
    /// player cancels this object, so a resolver that ignores task cancellation still cannot publish its late route.
    @State var nextEpisodeRequest = TVNextEpisodeRequest()
    /// SharePlay preparation can outlive the menu action that began it. Keep its result bound to this player.
    @State var sharePlayRequest = SharePlayActivationRequest()
    @State var sharePlayNotice: SharePlayActivationNotice?
    /// Natural completion may need an on-demand episode/source lookup after the decoder has retired.
    @State var resolvingNextEpisode = false
    /// A natural lookup failure remains on the ended player until the viewer retries or chooses a destination.
    @State var naturalNextEpisodeRecovery: NaturalNextEpisodeRecovery?
    /// Addon subtitles and their source, changed atomically so old-file results cannot leak through a fallback.
    @State private var subtitleResult: ExternalSubtitleResult?
    /// Drives the full-screen source picker.
    @State private var showStreams = false
    /// Routes SwiftUI Back commands from HDMI-CEC remotes into the UIKit timing HUD when it is open.
    @State private var subtitleTimingBridge = SubtitleTimingBridge()
    /// Episode metadata fetched at play time, so the Info panel shows the episode name + air date and
    /// source validation has the runtime regardless of which play path launched it.
    @State var fetchedEpisode: Episode?
    /// The series' original language, fetched when the play route didn't carry it (e.g. a resume
    /// entry saved before we stored it) — drives the "Original language" audio auto-pick.
    @State var fetchedOriginalLanguage: String?

    /// True when this play is an episode, so the transport can offer "Next Episode".
    var isEpisodePlay: Bool {
        mediaID != nil && seasonNumber != nil && episodeNumber != nil
    }

    /// Tier 2 subtitle re-sync: ask the addon to align this subtitle to the stream audio (server-side
    /// alass), warm the result so the engine's fetch is a cache hit, then hand the URL back through
    /// `completion` — the controller (`PlayerHostController.applyResyncedSidecar`) is the one that
    /// actually routes the engine, so its own tracked `currentSidecarURL`/established-pick bookkeeping
    /// reflects the resync. The SAME external sub stays selected either way — the controller's
    /// `applyResyncedSidecar` never calls `applySidecar`, which is the one call that changes
    /// `subtitleChoice`.
    static func publishSubtitleResync(_ outcome: PlayerHost.SubtitleResyncOutcome,
                                      request: PlayerHost.SubtitleResyncRequest,
                                      model: PlayerModel, locale: Locale,
                                      defaults: UserDefaults = .standard) {
        switch outcome {
        case .synced(_, let viaSparse, let offset):
            SubtitleResyncReceiptStore.remember(contentKey: request.contentKey,
                                                 releaseIdentity: request.source.releaseIdentity,
                                                 subtitleURL: request.subtitle.url,
                                                 offset: offset, viaSparse: viaSparse,
                                                 audioStreamIndex: request.audioStreamIndex,
                                                 defaults: defaults)
            model.showResyncNotice(.subtitleSucceeded(offset), locale: locale)
            DenLog.shared.subtitle(.info, .resyncSucceeded(
                viaSparse: viaSparse, audioStreamIndex: request.audioStreamIndex))
        case .failed(let reason):
            model.showResyncNotice(.subtitleFailed(reason), locale: locale)
            DenLog.shared.subtitle(.info, .resyncFailed(
                diagnosticResyncFailure(reason), audioStreamIndex: request.audioStreamIndex))
        }
    }

    /// The closed failure class is the log field; the viewer-facing copy is never logged.
    static func diagnosticResyncFailure(_ reason: PlayerHost.SubtitleResyncFailureReason)
        -> SubtitleDiagnosticEvent.ResyncFailure {
        switch reason {
        case .invalidSubtitleURL: .invalidURL
        case .network: .network
        case .alignment: .alignment
        case .referenceUnavailable: .referenceUnavailable
        case .serviceUnavailable: .serviceUnavailable
        case .http: .http
        case .service: .serviceRefused
        }
    }

    static func subtitleResyncStartedMessage(locale: Locale) -> String {
        PlayerResyncLocalization.text("Re-syncing subtitles with audio…", locale: locale)
    }

    static func retryResyncTitle(locale: Locale) -> String {
        PlayerResyncLocalization.text("Retry re-sync", locale: locale)
    }

    private var subtitleLookupID: String? {
        guard let model, let sourceID = model.openedStreamIndex else { return nil }
        let candidate = candidates.indices.contains(sourceID) ? candidates[sourceID] : nil
        let url = candidate.map { model.hearthDeliveryURLs[$0] ?? $0 }
        return "\(sourceID)|\(url?.absoluteString ?? "")"
    }

    private func resyncSource(for model: PlayerModel) -> PlayerHost.SubtitleResyncSource? {
        guard !isHearthCandidate(model.currentStreamIndex) else { return nil }
        return playingStream.url.map {
            .init(streamID: model.currentStreamIndex, streamURL: $0, releaseIdentity: playingStream.identity)
        }
    }

    private func performSubtitleResync(_ request: PlayerHost.SubtitleResyncRequest) async
        -> PlayerHost.SubtitleResyncOutcome {
        await Self.resyncOutcome(for: request.subtitle, against: request.source.streamURL,
                                 releaseIdentity: request.source.releaseIdentity,
                                 audioStreamIndex: request.audioStreamIndex, http: app.subtitleHTTP)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                content(for: model)
            } else {
                ProgressView().tint(.white)
                    .accessibilityLabel("Loading")
            }
            if resolvingNextEpisode {
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 20) {
                        // The text beside it says what is being waited for.
                        ProgressView().tint(.white).accessibilityHidden(true)
                        Text("Checking for the next episode…")
                            .foregroundStyle(.white)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("next_episode_lookup")
            }
        }
        .overlay(alignment: .top) {
            if let preparing = model?.preparing {
                preparingNotice(preparing)
            } else if let toast = model?.toastMessage {
                playerNotice(Text(toast))
                    .accessibilityIdentifier("player_toast")
                    .task(id: toast) {
                        // The toast self-dismisses after 4 s, so a VoiceOver user who isn't focused on it
                        // would never learn it appeared — announce it instead of relying on focus.
                        AccessibilityNotification.Announcement(toast).post()
                        try? await Task.sleep(for: .seconds(4))
                        guard model?.toastMessage == toast else { return }
                        if model?.resyncNotice != nil {
                            model?.clearResyncNotice()
                        } else {
                            model?.toastMessage = nil
                        }
                    }
            } else if let status = model?.bufferStatus {
                bufferStatusNotice(status,
                                   smallerBytes: model?.smallerAlternative()?.bytes,
                                   hasMultipleStreams: liveStreams.count > 1)
            }
        }
        .animation(.easeInOut, value: model?.toastMessage)
        .animation(.easeInOut, value: model?.preparing == nil)
        .animation(.easeInOut, value: model?.bufferStatus == nil)
        .accessibilityIdentifier("player_view")
        .performanceRoute(.player, covering: true)
        .onChange(of: locale.identifier, initial: true) { _, _ in
            model?.refreshResyncLocalization(locale: locale)
        }
        .onAppear {
            DenLog.shared.notice(.player, "play[\(playTraceID)] PlayerView appeared: candidates=\(candidates.count)")
            DenImagePipeline.logCacheSizes("at player open")
            if progressTarget == nil { progressTarget = PlaybackProgressTarget(app.activeProfile, subject: mediaID) }
            if remotePause == nil, let sync = progressTarget?.profile?.librarySync {
                remotePause = RemotePlayPause(device: sync.deviceID, since: Date(), identifier: mediaID)
            }
        }
        .task {
            PlaybackAudioSession.activate()
            if model == nil {
                DenLog.shared.info(.player, "play[\(playTraceID)] constructing PlayerModel")
                // Per-candidate size (from the addon metadata) so the health-escape can drop to a lighter
                // source when one repeatedly can't sustain.
                let sizes = streamMetadata.compactMapValues(\.sizeBytes)
                // Ordered audio preference for the engine's first-frame track pick: the user's preferred dub
                // first, then the title's original language (known synchronously for episodes; a movie's
                // resolves async and the app-side pick covers that case). Empty ⇒ keep the container default.
                let preferredAudio = [app.preferences.preferredAudioLanguage,
                                      seriesItem?.originalLanguage].compactMap { $0 }
                // Values, not `self`: the model keeps this closure, and a closure holding the view holds the
                // view's `@State` storage, which holds the model — a cycle that kept every closed player, its
                // engine and its buffers alive for the rest of the run.
                let deadStreams = app.deadStreams, deadKey = deadContentKey, metadata = streamMetadata
                let hearthSources = hearthPlaybackSources
                let playerModel = PlayerModel(candidates: candidates, startAt: startAt, headers: headers, sizes: sizes,
                                              streamLabels: streamLabels,
                                              streamFilenames: streamMetadata.compactMapValues(\.filename),
                                              metadata: streamMetadata,
                                              hearthPlaybackSources: hearthSources,
                                              sourceReadiness: hearthPlaybackReadiness,
                                              measurementNeedsPreparation: Set(hearthPlaybackReadiness.compactMap {
                                                  [.preparing, .unavailable].contains($0.value) ? $0.key : nil
                                              }),
                                              hearthContinuityID: effectiveHearthContinuityID,
                                              hearthPlayback: hearthSources.isEmpty ? nil
                                                : HearthPlaybackSessionController(
                                                    http: app.http, product: .appleTV,
                                                    interfaceLocale: app.preferences.interfaceLanguage.rawValue,
                                                    delivery: OriginRoutes.shared.reachesHome ? .lan : .remote,
                                                    capabilityChecks: .shared
                                                ),
                                              hearthSubtitleLanguages: HearthTrackMatching.requestedSubtitleLanguages(
                                                  preferred: nativeSubtitleLanguagesForLoad,
                                                  shown: app.preferences.shownSubtitleLanguages,
                                                  interfaceLanguage: app.preferences.interfaceLanguage.rawValue
                                              ),
                                              hearthTrackViewer: playerMeta.trackViewer,
                                              hearthOriginalLanguage: seriesItem?.originalLanguage ?? fetchedOriginalLanguage,
                                              preferredAudioLanguages: preferredAudio,
                                              preferredSubtitleLanguages: nativeSubtitleLanguagesForLoad,
                                              playResults: playResults,
                                              onDeadStream: { url in
                                                  deadStreams.markDead(
                                                      url, content: deadKey,
                                                      filename: metadata[url]?.filename,
                                                      sourceOptionID: hearthSources[url]?.sourceOptionID
                                                  )
                                              },
                                              scrobbler: mediaID.flatMap {
                                                  app.watchSync.scrobbler(
                                                      for: $0, season: seasonNumber, episode: episodeNumber)
                                              })
                model = playerModel
                if let expectedRuntime { playerModel.expectedRuntime = expectedRuntime }
                if firstSourceIsViewers { playerModel.playbackSession.viewerChosen = [0] }
                playerModel.refreshResyncLocalization(locale: locale)
                if let routeID, let mediaID {
                    router.installRemotePlayback(routeID: routeID, mediaID: mediaID,
                                                 season: seasonNumber, episode: episodeNumber) { [weak playerModel] push in
                        guard let playerModel else { return }
                        switch push.action {
                        case .play: playerModel.play()
                        case .pause: playerModel.pause()
                        case .skip: playerModel.skip(by: push.offsetSeconds ?? 0)
                        }
                    }
                }
                installSystemMediaSession(for: playerModel, presentationActive: scenePhase == .active)
                DenLog.shared.info(.player, "play[\(playTraceID)] PlayerModel constructed")
            }
            if !PlaybackFlags.summary.isEmpty {
                DenLog.shared.info(.player, "playback flags: \(PlaybackFlags.summary)")
            }
            DenLog.shared.notice(.player, "play[\(playTraceID)] starting PlayerModel")
            // The engine reads the audio route (channel count → surround or stereo bridge) as it loads, so the
            // session activated above must be live first. Awaited, not blocked on: main stays free meanwhile.
            await PlaybackAudioSession.settled()
            await model?.start()
            DenLog.shared.notice(.player, "play[\(playTraceID)] PlayerModel start returned")
        }
        .task(id: subtitleLookupID) {
            // Resolved per SOURCE, not once per play: the OSHash + filename sent to the addon describe the
            // file that is actually playing, and after an auto-fallback that is a different release. Keyed
            // on the source handed to the engine so a switch re-asks — a subtitle "hash matched" against the
            // release you are no longer watching is out of sync with what's on screen. Keyed on the hand-off
            // rather than the index so the hash's two range reads come after the ask before opening: the addon
            // has minted the link by then and serves them from it, where reading alongside the ask cost two
            // more debrid resolves at the start of every play.
            guard let mediaID, let sourceID = model?.openedStreamIndex,
                  !PlaybackFlags.externalSubtitlesDisabled,
                  model?.hearthTracks?.hasServerTracks != true else { return }
            let subtitles = await app.subtitles.subtitles(for: mediaID, season: seasonNumber,
                                                          episode: episodeNumber, stream: playingStream)
            // A lookup the next source's replaced ends empty (its requests were cancelled); it mustn't overwrite
            // the list that one found.
            guard !Task.isCancelled else { return }
            let stream = playingStream
            let allowsResync = !isHearthCandidate(sourceID)
            subtitleResult = ExternalSubtitleResult(streamID: sourceID, subtitles: subtitles.map {
                let restored = allowsResync
                    ? Self.restoredResync(contentKey: contentKey, stream: stream, subtitleURL: $0.url)
                    : nil
                return PlayerHost.ExternalSub(id: $0.id, language: $0.language,
                                              url: restored?.url ?? $0.url,
                                              release: $0.release, hd: $0.hd,
                                              hashMatch: $0.hashMatch, trusted: $0.trusted,
                                              downloads: $0.downloads,
                                              machineTranslated: $0.machineTranslated,
                                              foreignPartsOnly: $0.foreignPartsOnly,
                                              looksDubbed: $0.looksDubbed,
                                              resyncedOffset: restored?.offset)
            })
        }
        .task { await resolveTitleMetadata() }
        .task { await resolveSkipSegments() }
        .task { await preparePlaybackActivitySession() }
        .task {
            // Persist progress while playing (not only on exit) so a crash / power-loss / TV restart resumes near
            // where you were. The shared policy saves at once when the position first counts, so an
            // early crash on a just-started episode doesn't fall back to the PREVIOUS episode's ~end, then every
            // 30 s. The same tick pauses for a play the same profile began on another device.
            var periodic = PlaybackProgressPersistencePolicy.Cadence()
            while !Task.isCancelled {
                try? await Task.sleep(for: PlaybackProgressPersistencePolicy.pollInterval)
                pauseIfPlayingElsewhere()
                guard !PlaybackFlags.progressRecordDisabled else { continue }
                let now = ContinuousClock.now
                emitActivityPeriodicProgress()
                if periodic.due(at: now), persistProgress(periodic: true, first: !periodic.hasSaved) { periodic.saved(at: now) }
            }
        }
        .task {
            // Stand up the seamless-binge coordinator for episode plays: it prefetches + quality/pack-locks
            // the next episode at halfway so a natural end can auto-advance instantly (VX-08).
            guard binge == nil, !PlaybackFlags.bingeDisabled,
                  let mediaID, let season = seasonNumber, let episode = episodeNumber else { return }
            binge = BingeCoordinator(
                app: app, seriesID: mediaID, season: season, episode: episode, seriesItem: seriesItem,
                title: title, currentBingeGroup: playingBingeGroup,
                preferredResolution: playingResolution,
                hearthContinuityID: effectiveHearthContinuityID)
        }
        // Source zero is only the initial ranking. Once the viewer chooses another release, continuity
        // follows the source that is actually playing and remembers it for later episodes of this series.
        .onChange(of: model?.currentStreamIndex) { _, _ in
            guard let mediaID else { return }
            binge?.updateAffinity(bingeGroup: playingBingeGroup, preferredResolution: playingResolution)
            progressTarget?.episodes?.rememberSourceAffinity(series: mediaID, bingeGroup: playingBingeGroup,
                                                             resolution: playingResolution)
            if let progress = model?.progress {
                binge?.prepareIfHalfway(time: progress.time, duration: progress.duration)
            }
        }
        // Fire the next-episode prefetch once we cross the halfway mark (the coordinator debounces to one run).
        // Observed by a view of its own: reading `progress.time` here would make the whole player body (the
        // host representable, the stream list, every modifier) re-evaluate on each tick.
        .background {
            if let model {
                PlayerProgressWatcher(model: model) { p in
                    syncMediaSession()
                    binge?.prepareIfHalfway(time: p.time, duration: p.duration)
                    binge?.warmIfNearEnd(time: p.time, duration: p.duration)
                }
            }
        }
        .onChange(of: model?.state) { _, state in
            syncMediaSession()
            // A pause is useful cross-device state even when the playhead has not changed since the last 30 s
            // save. Restamp and schedule it now so Web/mobile can offer guarded Resume for the next ten minutes.
            if state == .playing {
                emitActivityState(.playing)
                persistProgress(playing: true)
            } else if state == .paused {
                emitActivityState(.paused)
                persistProgress(playing: false)
            }
        }
        .onChange(of: fetchedEpisode?.name) { _, _ in mediaSession?.item = nowPlayingItem }
        .onChange(of: binge?.canAdvance, initial: true) { _, available in
            model?.allowsEndSkip = available == true
        }
        .onChange(of: app.preferences.autoSkipSegments, initial: true) { _, enabled in
            model?.autoSkip = enabled
        }
        // Menu exits the immersive cover (a fullScreenCover doesn't dismiss on Menu by default —
        // without this the player traps the user on every successful playback).
        .onExitCommand {
            guard !subtitleTimingBridge.dismissIfActive() else { return }
            persistProgress(final: true); model?.stop(); dismiss()
        }
        // Closing the app left playback running — still streaming from the debrid, for minutes, with
        // nothing on screen. Never auto-resumes: leaving is not a request to play.
        // An ALERT, not an overlay in the player's own view. The player is a UIKit controller that owns
        // focus for its transport, and a SwiftUI view layered over it is drawn but never joins the focus
        // system — pressing select activated the control BEHIND it. A presentation brings its own focus
        // environment, so its buttons are reachable without asking UIKit to surrender anything.
        .alert(stuckTitle, isPresented: stuckNoticeBinding, presenting: model) { model in
            // Leads when the link simply can't carry this release: a smaller one is the only thing that
            // changes the outcome, and waiting longer provably won't.
            if let smaller = model.smallerAlternative() {
                Button("Try a smaller release (\(StreamRow.sizeText(smaller.bytes)))") {
                    Task { await model.playSmallerSource(smaller.index) }
                }
            }
            Button(model.effectiveStartAt > 0 ? "Start from the beginning" : "Try another source") {
                Task { model.effectiveStartAt > 0 ? await model.playFromStart() : await model.trySourceAfterStall() }
            }
            Button("Keep waiting", role: .cancel) { model.stuckNoticeDismissed = true }
        } message: { model in
            Text(stuckMessage(model))
        }
        .modifier(SlowStreamAlertModifier(
            isPresented: slowStreamNoticeBinding,
            model: model,
            hasMultipleStreams: liveStreams.count > 1,
            message: slowStreamMessage,
            onShowStreams: { showStreams = true }
        ))
        .alert("Getting the source ready… no progress yet", isPresented: preparingActionsBinding) {
            Button("Try another source") { Task { await model?.tryAnotherSource() } }
                .accessibilityIdentifier("player_try_another_source")
            Button("Cancel", role: .cancel) { persistProgress(final: true); model?.stop(); dismiss() }
                .accessibilityIdentifier("player_cancel_preparing")
        }
        .alert(sharePlayNoticeTitle, isPresented: sharePlayNoticeBinding) {
            Button("Retry") {
                if let activity = sharePlayActivity { startSharePlay(activity) }
            }
            .accessibilityIdentifier("shareplay_retry")
            Button("Cancel", role: .cancel) { sharePlayNotice = nil }
        } message: {
            Text(sharePlayNoticeMessage)
        }
        .alert(PlaybackMediaSession.primaryActivationTitle(locale: locale),
               isPresented: nowPlayingFailureBinding) {
            Button(PlaybackMediaSession.localizedAction("Retry", locale: locale)) {
                mediaSession?.retryPrimaryActivation()
            }
            .accessibilityIdentifier("now_playing_activation_retry")
            Button(PlaybackMediaSession.localizedAction("Dismiss", locale: locale), role: .cancel) {
                mediaSession?.dismissPrimaryActivationFailure()
            }
            .accessibilityIdentifier("now_playing_activation_dismiss")
        } message: {
            Text(PlaybackMediaSession.primaryActivationMessage(locale: locale))
        }
        .alert("Next episode unavailable", isPresented: naturalNextEpisodeRecoveryBinding) {
            if case .noSources? = naturalNextEpisodeRecovery {
                Button("Sources") { openNaturalNextEpisodeSources() }
                    .accessibilityIdentifier("next_episode_sources")
            }
            Button("Retry") { retryNaturalNextEpisode() }
                .accessibilityIdentifier("next_episode_retry")
            Button("Back", role: .cancel) { leaveNaturalNextEpisodeRecovery() }
                .accessibilityIdentifier("next_episode_back")
        } message: {
            Text(naturalNextEpisodeRecoveryMessage)
        }
        .onChange(of: scenePhase) { _, phase in handlePlaybackScenePhase(phase) }
        // Natural end of the stream → auto-advance to the prefetched next episode (VX-08) if one is ready,
        // else leave the player instead of sitting on a black frame. The queued route is presented from
        // `onDisappear`, once this cover has finished tearing down.
        .onChange(of: model?.finished) { _, done in
            if done == true { handleNaturalEnd() }
        }
        // Presented, like the stuck notice, so its buttons get focus over the UIKit player.
        .alert("Still watching?", isPresented: stillWatchingBinding) {
            Button("Continue") { continueAfterPrompt() }
            // Cancel role: Menu on the prompt lands here, so it leaves for the title page, never the app.
            Button("Back", role: .cancel) { leaveAfterPrompt() }
        } message: {
            Text(stillWatchingMessage)
        }
        .task(id: router.stillWatchingNext?.id) { await stopIfUnanswered() }
        .onDisappear(perform: playerDidDisappear)
    }

    /// Keep teardown out of the already-large SwiftUI modifier expression. The order is deliberate: revoke
    /// asynchronous publishers and remote control before the final progress write, then release playback and
    /// only publish route closure after the media session has ended.
    private func playerDidDisappear() {
        DenLog.shared.notice(.player, "play[\(playTraceID)] PlayerView disappeared")
        resolvingNextEpisode = false
        naturalNextEpisodeRecovery = nil
        nextEpisodeRequest.cancel()
        sharePlayRequest.cancel()
        sharePlayNotice = nil
        if let routeID { router.removeRemotePlayback(routeID: routeID) }
        // Every deliberate exit saved and stopped before dismissing; saving the same position again
        // repeats a den-core merge and a ledger write for nothing.
        if model?.isStopped != true, finalProgressReceipt == nil { persistProgress(final: true) }
        let threshold = addonVideo != nil ? 0.9 : LibraryRecord.watchedThreshold
        let nearEnd = (model?.progress.duration ?? 0) > 0
            && (model?.progress.time ?? 0) / (model?.progress.duration ?? 1) >= threshold
        finishPlaybackActivity(completed: model?.finished == true || model?.creditsReached == true || nearEnd)
        model?.stop(); binge?.cancel()
        DenImagePipeline.logCacheSizes("at player close")
        endSystemMediaSession()
        if let routeID { router.playerClosed(routeID) } else { router.advanceIfPending() }
    }

    /// Identity for per-title artefacts kept between plays (trick-play tiles). Episode coordinates
    /// are part of it so two episodes of a series never share tiles. Nil for the bundled
    /// sample/trailers, which have no `mediaID` and simply don't persist.

    @ViewBuilder
    private func content(for model: PlayerModel) -> some View {
        if model.endReason?.isTitleUnavailable == true {
            unavailableOverlay()
        } else if let message = model.errorMessage {
            // Show the failure + recovery even if no backend was ever created (e.g. every
            // candidate failed before one could open) — otherwise it's a black screen (UX-04).
            errorOverlay(message, model)
        } else if let aether = model.backend as? AetherBackend {
            aetherContent(aether, model: model)
        } else {
            ProgressView().tint(.white)
                .accessibilityLabel("Loading")
        }
    }

    /// Native tvOS player chrome (AVPlayerViewController via AetherEngine). The engine plays every
    /// container, so one host supplies transport, track selection and playback recovery for every source.
    private func aetherContent(_ aether: AetherBackend, model: PlayerModel) -> some View {
        ZStack {
            playerHost(aether, model: model)
            // Cover the player until confirmed — which is now the first RENDERED frame, so this hides
            // a source that never comes up while the fallback cycles past it, not a takedown clip.
            if let cover = Self.cover(model) { coverView(cover) }
            if let message = model.errorMessage { errorOverlay(message, model) }
        }
        .animation(.easeOut(duration: 0.25), value: model.videoConfirmed)
    }

    private func isHearthCandidate(_ index: Int) -> Bool {
        candidates.indices.contains(index) && hearthPlaybackSources[candidates[index]] != nil
    }

    private func skipsExternalSubtitleLookup(for model: PlayerModel) -> Bool {
        mediaID == nil || PlaybackFlags.externalSubtitlesDisabled
            || model.hearthTracks?.hasServerTracks == true
    }

    private func effectiveExternalSubtitles(for model: PlayerModel) -> ([PlayerHost.ExternalSub], Int?) {
        if model.hearthTracks?.subtitles.isEmpty == false {
            return ([], nil)
        }
        if !addonSubtitles.isEmpty {
            let mapped = addonSubtitles.compactMap { track -> PlayerHost.ExternalSub? in
                guard let url = track.deliveryURL else { return nil }
                return PlayerHost.ExternalSub(
                    id: track.id, language: track.language, url: url, release: track.label,
                    hd: false, hashMatch: false, trusted: false, downloads: 0,
                    machineTranslated: false, foreignPartsOnly: false, looksDubbed: false,
                    resyncedOffset: nil
                )
            }
            if !mapped.isEmpty {
                return (mapped, model.currentStreamIndex)
            }
        }
        return (subtitleResult?.subtitles ?? [], subtitleResult?.streamID)
    }

    // swiftlint:disable:next function_body_length
    private func playerHost(_ aether: AetherBackend, model: PlayerModel) -> some View {
        let streams = liveStreams
        let subs = effectiveExternalSubtitles(for: model)
        let smallerSwitch = model.speedSwitchSuggestion
        return PlayerHost(engine: aether.engine, locale: locale, playTraceID: playTraceID, meta: playerMeta,
                   externalSubtitles: subs.0, externalSubtitleStreamID: subs.1,
                   externalSubtitleLookupSkipped: skipsExternalSubtitleLookup(for: model),
                   shownSubtitleLanguages: app.preferences.shownSubtitleLanguages,
                   maxSubtitlesPerLanguage: app.preferences.maxSubtitlesPerLanguage, streams: streams,
                   currentStream: model.currentStreamIndex, neutralTracks: model.hearthTracks,
                   onSelectNeutralAudio: { model.selectHearthAudio($0) },
                   onSelectNeutralSubtitle: { model.selectHearthSubtitle($0) },
                   onNeutralEngineTracksUpdated: { model.applyHearthSubtitleDelivery() },
                   subtitleResyncSource: resyncSource(for: model),
                   onShowStreams: streams.count > 1 ? { showStreams = true } : nil,
                   smallerStreamTitle: smallerSwitch.map { "Smaller (\(StreamRow.sizeText($0.bytes)))" },
                   onSwitchToSmallerStream: smallerSwitch.map { suggestion in
                       { Task { await model.playSmallerSource(suggestion.index) } }
                   },
                   onShowDetails: mediaID.map { id in
                       { persistProgress(final: true); model.stop(); dismiss(); router.push(id) }
                   },
                   skipLabel: model.activeSkip?.kind.localizedSkipLabel(locale: locale),
                   skipCountdown: model.autoSkipPrompt?.segment == model.activeSkip
                       ? model.autoSkipPrompt?.secondsRemaining : nil,
                   onSkip: { model.skipActiveSegment() },
                   onCancelSkip: model.autoSkipPrompt == nil ? nil : { model.cancelAutoSkip() },
                   onAVResync: { Task { await model.resyncAudioVideo(locale: locale) } },
                   onResync: performSubtitleResync,
                   onResyncStarted: { _ in model.showResyncNotice(.subtitleProgress, locale: locale) },
                   onResyncPublished: {
                       Self.publishSubtitleResync($1, request: $0, model: model, locale: locale)
                   },
                   onSubtitleLanguageChange: { rememberSubtitleLanguage($0, for: model) },
                   onAudioLanguageChange: { model.keptAudioLanguage = $0 },
                   onForeignOnlyAudio: { found, stream in Task { await model.audioIsForeign(found, streamIndex: stream) } },
                   onNextEpisode: isEpisodePlay ? { playNextEpisode(model) } : nil,
                   onTogglePlayPause: { model.togglePlayPause() },
                   // An explicit pause from the iPhone Remote / HDMI-CEC is viewer input too.
                   onExternalPause: { router.noteRemoteInput(); model.honorExternalPause() },
                   onRemoteInput: { router.noteRemoteInput() },
                   onPictureInPictureChange: { pictureInPictureActive = $0 },
                   onRestorePictureInPicture: { pictureInPictureActive = false },
                   onStartSharePlay: sharePlayActivity.map { activity in
                       { startSharePlay(activity) }
                   },
                   subtitleTimingBridge: subtitleTimingBridge,
                   onSeek: { target in model.noteSeek(to: target) },
                   onPlayFromStart: { Task { await model.playFromStart() } },
                   onExit: { persistProgress(final: true); model.stop(); dismiss() })
        .ignoresSafeArea()
        .fullScreenCover(isPresented: $showStreams) {
            // Reuses the language the player resolved for audio-track selection when labelling dubs.
            StreamSelectionView(streams: streams, current: model.currentStreamIndex,
                                originalLanguage: seriesItem?.originalLanguage ?? fetchedOriginalLanguage,
                                preferredAudio: app.preferences.preferredAudioLanguage,
                                runtime: model.effectiveRuntime,
                                linkMbps: model.measuredLinkMbps,
                                shortfall: model.bufferStatus?.shortfall,
                                recommendedSmallerID: model.speedSwitchSuggestion?.index) {
                model.selectStream(index: $0)
            }
        }
    }

    private func errorOverlay(_ message: String, _ model: PlayerModel) -> some View {
        ContentUnavailableView {
            Label("Couldn’t play", systemImage: "exclamationmark.triangle")
        } description: {
            // Runtime recovery values do not use SwiftUI's LocalizedStringKey overload. Resolve the exact
            // shared key so visible and VoiceOver copy follow this profile's language.
            Text(verbatim: AppLocalization.string(message, locale: locale))
        } actions: {
            if model.canRetryResync {
                Button(Self.retryResyncTitle(locale: locale)) {
                    Task { await model.resyncAudioVideo(locale: locale) }
                }
                    .accessibilityIdentifier("player_retry_resync")
            }
            // Recover without leaving the player a dead-end: jump to Sources to pick another
            // stream (UX-04). Only when we know which title this is.
            if let mediaID {
                Button("Pick another source") {
                    dismiss()
                    router.push(SourcesRoute(identifier: mediaID, season: seasonNumber, episode: episodeNumber))
                }
                .accessibilityIdentifier("player_try_sources")
            }
            Button("Back") { dismiss() }.accessibilityIdentifier("player_back_button")
        }
        .accessibilityIdentifier("player_error")
    }

    func installPlaybackStopHook(on model: PlayerModel) {
        model.prepareUIForStop = { [weak subtitleTimingBridge] in
            subtitleTimingBridge?.prepareForPlaybackStop()
        }
    }
}

/// What this play is *of* — the metadata TMDB holds rather than the stream does. Resolved once at play
/// time so every entry point (detail, resume, binge auto-advance) gets it, not just the ones whose route
/// happened to carry it.
extension PlayerView {
    func resolveTitleMetadata() async {
        // The episode's name/air date (Info panel) and runtime (source validation), plus the series'
        // original language (audio auto-pick), when the play route didn't carry them.
        guard let mediaID else { return }
        if fetchedEpisode == nil, let season = seasonNumber, let ep = episodeNumber {
            let episodes = (try? await app.discovery.episodes(seriesID: mediaID.id, season: season)) ?? []
            fetchedEpisode = episodes.first { $0.episodeNumber == ep }
        }
        // How long this title should run, so a source that plainly isn't it (an 8-minute file for a
        // 45-minute episode) is skipped instead of played. The episode's own runtime when we have it;
        // `MediaDetail.runtime` covers the rest (a movie's length, or a series' representative episode
        // length).
        if let minutes = fetchedEpisode?.runtime, minutes > 0 {
            model?.expectedRuntime = TimeInterval(minutes * 60)
        }
        let needsLanguage = seriesItem?.originalLanguage == nil && fetchedOriginalLanguage == nil
        guard needsLanguage || model?.expectedRuntime == nil,
              let detail = try? await app.discovery.detail(mediaID).detail else { return }
        if needsLanguage {
            fetchedOriginalLanguage = detail.originalLanguage
            model?.hearthRuntime.originalLanguage = detail.originalLanguage
        }
        if model?.expectedRuntime == nil, let minutes = detail.runtime, minutes > 0 {
            model?.expectedRuntime = TimeInterval(minutes * 60)
        }
    }
}
