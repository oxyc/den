import DenKit
import Foundation

/// Unobserved Hearth session runtime state kept out of `PlayerModel`'s stored property list.
struct HearthRuntimeState {
    var subtitleLanguages: [String] = []
    var trackViewer: TrackAutoPick.Viewer?
    var originalLanguage: String?
    var heartbeatTask: Task<Void, Never>?
    var sessionExpired = false
    var deliveryExpiresAt: Date?
    var displayPresetToken: Int?
    var didAutoPickSubtitle = false
    var appliedSidecarURL: URL?
}

/// Which source plays next, and how long the one playing now has earned — split from `PlayerModel` so
/// that file stays about driving the engine. The members it reaches are internal rather than private for
/// exactly that split (as with `PlayerModel+Health`).
extension PlayerModel {
    func resetHearthPerSourceState(preserveTracks: Bool) {
        if !preserveTracks {
            hearthAudioTracks = []
            hearthSubtitleTracks = []
            hearthTracks = nil
            hearthTrackHandles = [:]
            hearthRuntime.didAutoPickSubtitle = false
        }
        hearthRuntime.sessionExpired = false
        if !preserveTracks { hearthRuntime.deliveryExpiresAt = nil }
        hearthRuntime.displayPresetToken = nil
        hearthRuntime.appliedSidecarURL = nil
        cancelHearthHeartbeat()
    }

    var isHearthDeliveryExpiring: Bool {
        hearthRuntime.deliveryExpiresAt.map { $0.timeIntervalSinceNow <= 60 } ?? false
    }

    func handleOpenFailure(url: URL, freshLink: Bool, resumeAt: TimeInterval, failure: PlaybackFailure?) async {
        if !freshLink, hearthPlaybackSources[url] != nil,
           failure?.kind == "sourceRefused",
           let code = failure?.code, code == 401 || code == 403 {
            log.warning(.player, "source \(index) Hearth delivery refused (\(code)) — renewing link once")
            await load(index: index, resumeAt: resumeAt, freshLink: true)
            return
        }
        await sourceFailed(stage: "failed to open", failure: failure)
    }

    func cancelHearthHeartbeat() {
        hearthRuntime.heartbeatTask?.cancel()
        hearthRuntime.heartbeatTask = nil
    }
    /// The next ready candidate, or nil when the rest of the list would each queue a debrid download.
    func fallbackIndex() -> Int? { playbackSession.nextReady() }

    /// Count reloads of this same source that never got going from a resume point (see `reachableResume`).
    func noteReload(of index: Int) {
        telemetryLogger.session.attempts += 1
        let reloadingSameSource = index == self.index && generation > 0
        if !reloadingSameSource {
            unplayedResumeReloads = 0
        } else if effectiveStartAt > 0, !sourceEverPlayed {
            unplayedResumeReloads += 1
        }
    }

    /// A resume point this source can't reach turns every reload into the same wait: each one re-asks for the
    /// same unreachable offset, and the only exit was the viewer tapping "Start from the beginning". After two
    /// reloads that never got going, start from the beginning without being asked.
    func reachableResume(_ resume: TimeInterval) -> TimeInterval {
        guard resume > 0, unplayedResumeReloads >= 2 else { return resume }
        log.warning(.player, "source \(index) reloaded \(unplayedResumeReloads)× without reaching its resume point "
                    + "— starting it from the beginning")
        showToast("Couldn’t reach where you left off — starting from the beginning.")
        unplayedResumeReloads = 0
        return 0
    }

    /// Open the neutral Hearth playback session when this candidate belongs to Hearth; a play ticket is asked until
    /// it stops answering "preparing" (`admitTicket`); any other direct link opens immediately.
    func preflight(_ url: URL, freshLink: Bool, generation loadGeneration: Int) async -> Bool {
        if let source = hearthPlaybackSources[url], let hearthPlayback {
            return await hearthPreflight(
                source, candidateURL: url, freshLink: freshLink,
                generation: loadGeneration, controller: hearthPlayback
            )
        }
        return await admitTicket(url, generation: loadGeneration)
    }

    /// Ask a play ticket before the engine opens it, and wait while it answers 202 (`PlayTicketAnswer`).
    ///
    /// The engine cannot read a 202: it probed the JSON body as the file, wrote SDR display criteria for a Dolby
    /// Vision release, and reopened the stream once the ticket redirected — a TV mode switch and seconds of black
    /// mid-playback. The ask goes to the address and headers the engine opens (`PlaybackSession.route`), and the
    /// link the service mints for it is the one its link memo serves the engine a moment later. What each answer
    /// means is the shared session's (`PlaybackSession.ticketAnswered`): a dead ticket moves on at once, a preparing
    /// one is shown as `preparing` until its deadline. Returns whether the load should go on to open it.
    func admitTicket(_ url: URL, generation loadGeneration: Int) async -> Bool {
        guard PlayTicket.isTicket(url) else { return true }
        let routed = PlaybackSession.route(url, headers: headers[url])
        let asked = ContinuousClock.now
        var reportedWait = false
        while true {
            let answer = await ticketAsking.ask(routed.url, routed.headers)
            guard generation == loadGeneration else { return false }
            let waited = Double(Perf.since(asked)) / 1000
            switch playbackSession.ticketAnswered(answer, waited: waited) {
            case .open:
                telemetryLogger.session.startPhases.askMs = Perf.since(asked)
                preparing = nil
                return true
            case .decide(let decision):
                preparing = nil
                let event = answer == .dead ? "source \(index) ticket answered dead"
                    : "source \(index) still preparing after \(Int(waited))s"
                await apply(decision, after: event)
                return false
            case .wait(let delay, let status):
                if !reportedWait {
                    log.info(.player, "source \(index) ticket answered 202 — waiting for its redirect before opening it")
                    reportedWait = true
                }
                preparing = status
                do {
                    try await ticketAsking.sleep(delay)
                } catch {
                    return false
                }
                guard generation == loadGeneration else { return false }
            }
        }
    }

    /// The shared session for a play's candidates. Only a source the list called ready counts as one; a source it
    /// reported nothing for is unknown.
    static func session(_ candidates: [URL], readiness: [URL: SourceListReadiness], needsPreparation: Set<URL>,
                        sizes: [URL: Int], metadata: [URL: StreamMetadata]) -> PlaybackSession {
        PlaybackSession(candidates: candidates.map { url in
            PlaybackSession.Candidate(readiness: needsPreparation.contains(url) ? .preparable
                                          : SourceAvailability.Readiness(listed: readiness[url]),
                                      sizeBytes: sizes[url],
                                      codec: metadata[url]?.videoCodec?.rawValue,
                                      container: metadata[url]?.container)
        }, storedRates: .init(ready: DeliveryRateStore.ceiling(.ready),
                              prepared: DeliveryRateStore.ceiling(.prepared)))
    }

    /// "Try another source" while the current one prepares with no progress (`SourceAvailability.Preparing`).
    func tryAnotherSource() async {
        let decision = playbackSession.tryAnother()
        if case .next(let next) = decision.step { playbackSession.viewerChosen.insert(next) }
        // Supersedes the wait in `admitTicket`, which would otherwise keep asking behind an end state.
        generation += 1
        preparing = nil
        await apply(decision, after: "viewer asked for another source while source \(index) prepared")
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func hearthPreflight(
        _ source: HearthPlaybackSource, candidateURL: URL, freshLink: Bool,
        generation loadGeneration: Int, controller: HearthPlaybackSessionController
    ) async -> Bool {
        do {
            var retriesRemaining = 1
            let preparingStarted = ContinuousClock.now
            let requestedStartAt = effectiveStartAt > 0 ? effectiveStartAt : nil
            var result = try await controller.open(
                source, strategy: .explicit(sourceOptionID: source.sourceOptionID),
                continuityID: hearthContinuityID, languages: hearthLanguagesForLoad,
                startAt: requestedStartAt, renewing: freshLink
            )
            var showedPreparingToast = false
            while generation == loadGeneration {
                switch result {
                case .delivery(let delivery):
                    hearthDeliveryURLs[candidateURL] = delivery.url
                    hearthRuntime.deliveryExpiresAt = delivery.expiresAt
                    hearthRuntime.sessionExpired = false
                    if showedPreparingToast { toastMessage = nil }
                    if delivery.url.pathExtension.lowercased() == "m3u8" {
                        clearDisplayCriteriaPresetIfNeeded()
                    }
                    await refreshHearthTrackInventory(controller: controller)
                    await autoPickHearthSubtitleIfNeeded(controller: controller, candidateURL: candidateURL,
                                                         loadGeneration: loadGeneration)
                    return generation == loadGeneration
                case .external(let action):
                    openExternalPlaybackAction(action)
                    finished = true
                    return false
                case .pending(let representation):
                    showedPreparingToast = true
                    toastMessage = representation.progressText ?? "Preparing source…"
                    if representation.availability == .unavailable,
                       representation.allowedActions.contains(.replace), let next = fallbackIndex() {
                        await load(index: next, resumeAt: effectiveStartAt)
                        return false
                    }
                    guard representation.availability == .preparing else {
                        errorMessage = representation.progressText ?? "This source is still preparing."
                        return false
                    }
                    let waited = Double(Perf.since(preparingStarted)) / 1000
                    if let decision = playbackSession.stillPreparing(waited: waited) {
                        await apply(decision, after: "Hearth source \(index) still preparing after \(Int(waited))s")
                        return false
                    }
                    try await Task.sleep(for: .seconds(1))
                    guard let refreshed = try await controller.refresh() else { return false }
                    result = refreshed
                case .failed(let representation):
                    guard let failure = representation.failure else {
                        errorMessage = "This source is unavailable."
                        return false
                    }
                    if failure.scope == .source {
                        if failure.code == .notFound {
                            onDeadStream?(candidateURL)
                        }
                        if representation.allowedActions.contains(.replace), let next = fallbackIndex() {
                            await load(index: next, resumeAt: effectiveStartAt)
                            return false
                        }
                    }
                    if retriesRemaining > 0, failure.scope != nil, failure.code != .notFound,
                       representation.allowedActions.contains(.retry) {
                        retriesRemaining -= 1
                        let delay = max(0.25, failure.retryAt?.timeIntervalSinceNow ?? 0)
                        toastMessage = failure.displayText
                        try await Task.sleep(for: .seconds(delay))
                        guard generation == loadGeneration else { return false }
                        if let retried = try await controller.retry() {
                            result = retried
                            continue
                        }
                    }
                    errorMessage = failure.displayText
                    backend?.stop()
                    return false
                }
            }
            return false
        } catch is CancellationError {
            return false
        } catch HearthPlaybackClientError.updateRequired(let message) {
            errorMessage = message.isEmpty ? "Update Required" : message
            backend?.stop()
            return false
        } catch {
            errorMessage = "The source service is unavailable. Try again."
            backend?.stop()
            return false
        }
    }

    func refreshHearthTrackInventory(controller: HearthPlaybackSessionController) async {
        guard let representation = await controller.representation else { return }
        if !representation.healthNotices.isEmpty {
            toastMessage = representation.healthNotices.joined(separator: "\n")
        }
        guard let tracks = representation.tracks, tracks.hasServerTracks else {
            hearthTracks = nil
            hearthAudioTracks = []
            hearthSubtitleTracks = []
            hearthTrackHandles = [:]
            return
        }
        hearthTracks = tracks
        var handles: [Int: String] = [:]
        hearthAudioTracks = tracks.audio.enumerated().map { offset, track in
            let id = 100_000 + offset
            handles[id] = track.handle
            return MediaTrack(id: id, kind: .audio, label: track.label,
                              languageCode: track.language == "und" ? nil : track.language)
        }
        hearthSubtitleTracks = tracks.subtitles.enumerated().map { offset, track in
            let id = 200_000 + offset
            handles[id] = track.handle
            return MediaTrack(id: id, kind: .subtitle, label: track.label,
                              languageCode: track.language == "und" ? nil : track.language)
        }
        hearthTrackHandles = handles
    }

    var hearthLanguagesForLoad: HearthPlaybackLanguages? {
        let audio = audioLanguagesForLoad
        var subtitleList: [String] = []
        for lang in (keptSubtitleLanguages ?? []) + hearthRuntime.subtitleLanguages
            where !subtitleList.contains(lang) {
            subtitleList.append(lang)
        }
        let subtitles = subtitleList.isEmpty ? nil : Array(subtitleList.prefix(8))
        let original = hearthRuntime.originalLanguage ?? hearthRuntime.trackViewer?.originalLanguage
        guard !audio.isEmpty || subtitles != nil || original != nil else { return nil }
        return HearthPlaybackLanguages(
            audio: audio.isEmpty ? nil : audio,
            subtitleLanguages: subtitles,
            originalLanguage: original
        )
    }

    private func autoPickHearthSubtitleIfNeeded(
        controller: HearthPlaybackSessionController, candidateURL: URL, loadGeneration: Int
    ) async {
        guard generation == loadGeneration, !hearthRuntime.didAutoPickSubtitle,
              let tracks = hearthTracks, var viewer = hearthRuntime.trackViewer else { return }
        if let original = hearthRuntime.originalLanguage { viewer.originalLanguage = original }
        if let kept = keptSubtitleLanguages {
            viewer.subtitleIsExplicit = true
            viewer.subtitleLanguage = kept.first
        }
        hearthRuntime.didAutoPickSubtitle = true
        guard let picked = HearthTrackMatching.autoPickSubtitle(
                  tracks: tracks, viewer: viewer, filename: streamFilenames[candidateURL]),
              let representation = await controller.representation,
              representation.allowedActions.contains(.selectTracks) else { return }
        let resumeAt = effectiveStartAt > 0 ? effectiveStartAt : nil
        guard let selected = try? await controller.select(subtitle: picked.handle, startAt: resumeAt),
              generation == loadGeneration else { return }
        if case .delivery(let delivery) = selected {
            hearthDeliveryURLs[candidateURL] = delivery.url
            hearthRuntime.deliveryExpiresAt = delivery.expiresAt
            await refreshHearthTrackInventory(controller: controller)
        }
    }

    func syncHearthHeartbeat() {
        guard state == .paused, let hearthPlayback,
              candidates.indices.contains(index),
              hearthPlaybackSources[candidates[index]] != nil,
              !hearthRuntime.sessionExpired else {
            cancelHearthHeartbeat()
            return
        }
        guard hearthRuntime.heartbeatTask == nil else { return }
        let expectedGeneration = generation
        hearthRuntime.heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                let status = await hearthPlayback.heartbeat()
                guard let self, !Task.isCancelled, self.generation == expectedGeneration,
                      self.state == .paused else { return }
                if status == .expired {
                    self.hearthRuntime.sessionExpired = true
                    self.hearthRuntime.heartbeatTask = nil
                    self.log.info(.player, "Hearth session expired while paused — will renew on resume")
                    return
                }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    func renewExpiredHearthSessionIfNeeded() -> Bool {
        guard hearthRuntime.sessionExpired || isHearthDeliveryExpiring,
              candidates.indices.contains(index),
              hearthPlaybackSources[candidates[index]] != nil else { return false }
        hearthRuntime.sessionExpired = false
        let resumeAt = progress.time
        log.info(.player, "renewing expired Hearth session at \(Int(resumeAt))s")
        Task { [weak self] in await self?.load(index: self?.index ?? 0, resumeAt: resumeAt, freshLink: true) }
        return true
    }

    func applyHearthSubtitleDelivery() {
        guard let tracks = hearthTracks, let backend else { return }
        if let activeAudio = tracks.audioSelection.active,
           let track = tracks.audio.first(where: { $0.handle == activeAudio }),
           let matched = HearthTrackMatching.matchingTrack(
               for: track, in: tracks.audio, available: backend.audioTracks
           ) {
            let currentAudioID = (backend as? AetherBackend)?.engine.activeAudioTrackIndex
            if currentAudioID != matched.id {
                backend.selectTrack(matched)
            }
        }
        guard !tracks.subtitles.isEmpty else { return }
        guard let activeSub = tracks.subtitleSelection.active,
              let sub = tracks.subtitles.first(where: { $0.handle == activeSub }) else {
            hearthRuntime.appliedSidecarURL = nil
            backend.clearSubtitle()
            return
        }
        switch sub.delivery {
        case .sidecar(let url, _, _):
            if hearthRuntime.appliedSidecarURL != url {
                hearthRuntime.appliedSidecarURL = url
                (backend as? AetherBackend)?.addHearthSubtitle(url: url)
            }
        case .embedded, nil:
            hearthRuntime.appliedSidecarURL = nil
            if let matched = HearthTrackMatching.matchingTrack(
                for: sub, in: tracks.subtitles, available: backend.subtitleTracks
            ) {
                backend.selectTrack(matched)
            }
        }
    }

    /// The URL the engine opens for `url`, marking the hand-off.
    func handOff(_ url: URL, freshLink _: Bool) -> (url: URL, headers: [String: String]?) {
        telemetryLogger.session.startPhases.opened = .now
        openedStreamIndex = index
        if let delivered = hearthDeliveryURLs[url] { return (delivered, nil) }
        return PlaybackSession.route(url, headers: headers[url])
    }

    /// Is data actually arriving from the SOURCE? nil when there is no reading yet — which must be read as
    /// "don't know", never as "dead" (`StallPolicy.arriving`).
    var dataArriving: Bool? { StallPolicy.arriving(lastTelemetry) }

    /// The sustained rate this release needs, in Mbps (`PlaybackSession.requiredMbps`): the engine's measured
    /// bitrate once it has played some, before that its size spread over its runtime.
    ///
    /// The number that turns "it stopped" into something a viewer can act on: a 3.2 GB, 49-minute episode
    /// needs ~9 Mbps, and a link delivering 1.3 will never play it however long anyone waits. nil until
    /// the duration is known.
    var requiredMbps: Double? {
        progress.duration > 0 ? playbackSession.requiredMbps(duration: progress.duration) : nil
    }

    /// Whether this source played and then stopped, as opposed to never having started. Different problem,
    /// different sentence — and "it hasn't sent any video yet" is plainly false once a picture has run.
    var stalledAfterPlaying: Bool { progress.time - effectiveStartAt >= 2 }

    /// How many releases this play has to work with. One means the wait is the whole choice — there is no
    /// "try another" behind the button, and saying so beats sending the viewer to a list of one.
    var candidateCount: Int { candidates.count }

    /// The smaller release offered while this one can't keep up: the best that fits the measured rate, else
    /// the smallest real step down (`PlaybackSession.suggestedAlternative`).
    func smallerAlternative() -> (index: Int, bytes: Int)? {
        guard let pick = playbackSession.suggestedAlternative(), let bytes = sizes[candidates[pick]] else { return nil }
        return (pick, bytes)
    }

    /// Switch to a smaller release instead of waiting out a slow one.
    func playSmallerSource(_ target: Int) async {
        log.info(.player, "viewer chose a smaller release (\(target))")
        playbackSession.viewerChosen.insert(target)
        await load(index: target)
    }

    /// The release to escape a stream the link can't sustain: the best that fits the measured rate, else a real
    /// step lighter (`PlaybackSession.lighterAlternative`).
    func lighterFallbackIndex() -> Int? {
        let pick = playbackSession.lighterAlternative()
        if let pick, let rate = playbackSession.planningMbps, playbackSession.nextFitting() == pick {
            log.info(.player, "picking source \(pick), which fits \(String(format: "%.1f", rate)) Mbps "
                     + "(\(sizes[candidates[pick]].map { $0 / 1_048_576 } ?? 0) MiB)")
        }
        return pick
    }

    /// A source failed before it ever played. Whether to move on, condemn, or stop is decided by
    /// `PlaybackSession.failed`.
    func sourceFailed(stage: String, failure: PlaybackFailure?) async {
        let decision = playbackSession.failed(failure)
        await apply(decision, after: "source \(index) \(stage) failure=\(PlaybackSession.describe(failure))")
    }

    /// Perform the shared session's next step for the current source.
    func apply(_ decision: PlaybackSession.Decision, after event: String) async {
        let url = candidates[index]
        log.warning(.player, "\(event) → \(decision.logName)")
        if decision.condemnsCurrent { onDeadStream?(url) }
        switch decision.step {
        case .open:
            break
        case .next(let next):
            await load(index: next)
        case .end(let reason):
            end(reason)
        }
    }

    /// Stop trying and say so. The backend is stopped too: a source still loading behind the error screen
    /// could otherwise start playing, or switch the TV's display mode, under the message.
    func end(_ reason: PlaybackSession.EndReason) {
        backend?.stop()
        preparing = nil
        state = .failed(reason.logName)
        endReason = reason
        errorMessage = reason.message
        playResults?.failed(.failed)
    }

    /// Identity of the source playing now, keyed like a dead-stream mark so opaque Hearth source options
    /// and release filenames match across resolves.
    var currentStreamIdentity: String {
        let url = candidates[index]
        return DeadStreamStore.identity(
            url, filename: streamFilenames[url],
            sourceOptionID: hearthPlaybackSources[url]?.sourceOptionID
        )
    }
}
