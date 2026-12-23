import DenKit
import Foundation

/// The watchdog tick — split from `PlayerModel` so that file stays about loading and driving a source,
/// and this stays about reading what the engine reports each 120 ms and deciding what it means. The
/// members it reaches are internal rather than private for exactly that split (as with `PlayerModel+Stall`).
extension PlayerModel {
    /// Why a source may be treated as playable. The compatibility backstop is deliberately enough to uncover
    /// the player and preserve the recovery ladder, but elapsed time is not evidence that a frame was shown.
    private enum ConfirmationEvidence: String {
        case renderedFrame = "rendered frame"
        case playhead = "moving playhead"
        case compatibilityBackstop = "compatibility backstop"

        /// Recovery may trust a moving clock on compatibility backends, but the performance event promises a
        /// displayed frame. Only the renderer-owned signal may close that measurement.
        var provesFirstFrame: Bool { self == .renderedFrame }
    }

    private func confirmationEvidence(from backend: any PlayerBackend) -> ConfirmationEvidence? {
        if backend.hasRenderedFirstFrame == true { return .renderedFrame }
        if firstTickTime.map({ progress.time > $0 + 0.5 }) == true { return .playhead }
        if Date().timeIntervalSince(loadStartedAt) > confirmBackstop { return .compatibilityBackstop }
        return nil
    }

    private func confirmPlayback(state: PlaybackState, backend: any PlayerBackend) {
        guard state == .playing, let evidence = confirmationEvidence(from: backend) else { return }
        if !videoConfirmed {
            log.info(.player, "source \(index) confirmed playing via "
                     + "\(engineKind?.rawValue ?? "?") — \(evidence.rawValue)")
        }
        videoConfirmed = true
        if evidence.provesFirstFrame { endFirstFrameTiming() }
        // A Play on TV request is told "playing" only by its own player showing media: the elapsed-time backstop
        // uncovers the player but proves nothing was shown, so it never reports (den-spec play-results-v1 §3).
        if evidence != .compatibilityBackstop { playResults?.playing() }
    }

    /// Keep the "playhead last moved" clock, and the latch saying this source ever really played.
    ///
    /// A pause freezes the playhead legitimately, so it anchors the clock to now — as the stall ladder does
    /// with its own. Without that, a pause accumulates as time spent frozen and the watchdogs are handed the
    /// whole pause the moment it ends.
    private func notePlayheadMovement(paused: Bool) {
        // The freeze clock the END check reads, kept before the pause branch on purpose. A stream that runs
        // out pauses itself, so a clock a pause re-anchors can only ever say the picture is still moving —
        // which is why an episode that finished without reporting an end sat on its last frame instead of
        // handing over to the next one.
        if ResumePolicy.playheadMoved(progress.time, from: lastSeenPlayheadTime) {
            lastSeenPlayheadTime = progress.time
            playheadStillSince = Date()
        }
        if paused {
            playheadMovedAt = Date()
            return
        }
        guard ResumePolicy.playheadMoved(progress.time, from: lastPlayheadTime) else { return }
        // `lastPlayheadTime` starts at -1, so the FIRST observation always reads as movement even for a
        // playhead parked at 0. Fine for the "it moved" clock; not fine for the proving run, which must
        // only ever be fed by the picture genuinely advancing.
        let firstObservation = lastPlayheadTime < 0
        lastPlayheadTime = progress.time
        playheadMovedAt = Date()
        // Once a source has genuinely got going, it has started, and the "this isn't starting" prompt can
        // never be right about it again. Latched rather than tested live so that scrubbing back towards the
        // beginning can't re-arm it.
        // Not on the first observation, for the same reason: that reading can still be the previous
        // source's, and a stale position far past this load's start point would latch "started" for a
        // source that has not shown a single frame — silencing the one prompt that exists to say so.
        if !firstObservation,
           ResumePolicy.hasStarted(playhead: progress.time, startedAt: effectiveStartAt,
                                   threshold: Self.startedThreshold) {
            sourceEverPlayed = true
            unplayedResumeReloads = 0
        }
        if !firstObservation { noteSteadyPlayback() }
    }

    /// Follow the backend's decoder switch, so the view can cover the player while it runs.
    private func noteDecoderSwitch(_ switching: Bool) {
        guard switching != switchingDecoder else { return }
        log.info(.player, switching ? "decoder switch: covering the player until the new path shows a frame"
                                    : "decoder switch: done")
        switchingDecoder = switching
    }

    /// `perf: play: first frame` — once per player, when the backend reports a rendered frame.
    private func endFirstFrameTiming() {
        guard let timing = firstFrameTiming else { return }
        firstFrameTiming = nil
        let decode = lastTelemetry?.softwareDecode.map { $0 ? "software" : "hardware" } ?? "?"
        let now = ContinuousClock.now
        let milliseconds = Perf.end(
            timing, at: now,
            "source \(index) of \(candidates.count) · \(engineKind?.rawValue ?? "?") · decode=\(decode) · "
                + (measurementNeedsPreparation.contains(candidates[index]) ? "prepared" : "ready")
        )
        logStartPhases(started: timing.started, firstFrame: now)
        reportFirstFrame(totalMs: milliseconds)
    }

    /// Keep a pause out of the source's time to start and its time to a first frame. The pre-confirm watchdog
    /// measures from `loadStartedAt` by the wall clock, so pausing during the open and pressing play a
    /// minute later handed it the whole pause and condemned a cached release that was about to start; the
    /// no-frame check measures from `playingSince` the same way, so a pause before the first frame (the Dexter
    /// evening's 00:17 pause) counted as frozen the moment it ended.
    private func notePause(paused: Bool) {
        if paused {
            if pausedSince == nil { pausedSince = Date() }
            return
        }
        guard let pausedAt = pausedSince else { return }
        pausedSince = nil
        let pause = Date().timeIntervalSince(pausedAt)
        if !videoConfirmed { loadStartedAt = loadStartedAt.addingTimeInterval(pause) }
        if !everRenderedAFrame, let since = playingSince { playingSince = since.addingTimeInterval(pause) }
    }

    /// A source earns back the session stall budget only by playing CONTINUOUSLY (see `provingRun`).
    ///
    /// Framing for a second and stalling again has proved nothing — crediting it is what lets a reload loop
    /// run forever, and what let one bad source after another each start with a full budget.
    private func noteSteadyPlayback() {
        let since = steadyPlaybackSince ?? Date()
        steadyPlaybackSince = since
        guard StallPolicy.hasProvedItself(steadySince: since, now: Date(), provingRun: Self.provingRun)
        else { return }
        // A clean run clears the underrun cluster too: dips from before it say nothing about the link now.
        underrunTimes.removeAll()
        guard playbackSession.speedSwitches > 0 else { return }
        log.info(.player, "source \(index) has played \(Int(Self.provingRun))s uninterrupted — forgiving the "
                 + "switch budget spent on earlier sources")
        playbackSession.provedItself()
    }

    /// One watchdog tick. Internal, not private: the stall-input tests drive it directly rather than
    /// waiting on the 120 ms timer, so what it decides is assertable without wall-clock.
    func refreshState(generation: Int) async {
        guard generation == self.generation, let backend else { return }
        let newState = backend.state
        // What the backend reported last tick, so the end check below logs the edge rather than repeating
        // itself every 120 ms for as long as a rejected end persists.
        let wasEnded = state == .ended
        state = newState
        if newState == .playing, playingSince == nil { playingSince = Date() }
        noteDecoderSwitch(backend.isSwitchingDecoder)
        notePlayheadMovement(paused: newState == .paused)
        notePause(paused: newState == .paused)
        noteSeekPerformance(paused: newState == .paused)

        // Natural end of the stream → let the view dismiss instead of sitting on a black frame. An end just
        // after a seek, well short of the duration, is a truncated link rather than a finish; it falls through
        // to the stall ladder instead of marking the episode watched and auto-playing the next.
        let sinceSeek = Date().timeIntervalSince(lastSeekAt)
        // How long the picture has been still. A stream that reaches its last frame and never reports an end
        // is only tellable from one still playing by the playhead having stopped moving — measured by the
        // clock a pause does NOT re-anchor, because reaching the end is itself reported as a pause.
        let frozenFor = Date().timeIntervalSince(playheadStillSince)
        let ended = PlaybackFallback.isEndOfPlayback(state: newState, duration: progress.duration,
                                                     time: progress.time, sinceSeek: sinceSeek,
                                                     frozenFor: frozenFor)
        // Whether an episode handed over, and when it didn't, what the backend was actually reporting. An
        // auto-advance that silently fails to happen leaves nothing behind to read: the telemetry verdict is
        // printed on teardown either way and says nothing about whether an end was ever seen. The playhead
        // arriving at the duration is logged too, once — an end being REJECTED is the case with no other trace.
        let atEnd = progress.duration > 0 && progress.time >= progress.duration - PlaybackFallback.endSlack
        let firstArrival = atEnd && !endReachedLogged
        if atEnd { endReachedLogged = true }
        if ended || (newState == .ended && !wasEnded) || firstArrival {
            log.info(.player, "end check: \(ended ? "finishing" : "not a finish") — state \(newState), "
                     + "atEnd=\(atEnd), frozen \(Int(frozenFor))s, "
                     + "\(Int(sinceSeek))s since a seek")
        }
        if ended {
            finished = true
            return
        }

        // Aether's URL reload publishes `.error` and then throws. Before the throwing task resumes, this watcher
        // can see the terminal state; publish the same single recovery screen now instead of entering the
        // post-confirm stall path, which otherwise leaves a confirmed player failed behind native chrome.
        if case .failed = newState, videoConfirmed, manualResyncInFlight {
            presentResyncFailure()
            return
        }

        // Confirm on EVIDENCE of a picture, not on `.playing` plus a duration: the engine sets `.playing`
        // optimistically at `play()` and publishes a probe duration before the first frame, so a stream was
        // "confirmed" within ~120 ms and the whole of INITIAL buffering fell to the mid-playback ladder,
        // which anchors its watchdog at load time. Any ONE of the three confirms: the engine's rendered-
        // frame signal is the real painted-frame event, a moved playhead covers a backend that can't report it, and the
        // backstop covers a stream reporting no progress at all. A false rendered-frame flag is not
        // evidence of failure (audio-only never arms it), so it must not veto the other two. The backstop
        // intentionally preserves that playback/recovery behaviour. Neither inferred signal may close
        // the first-frame span or turn an abandoned session into one that claims to have painted a frame.
        confirmPlayback(state: newState, backend: backend)

        // After a stream is confirmed playing, a rebuffer (audio-track switch, transient dip) is normal
        // and must NOT advance to another source — but a *frozen playhead* (mid-playback stall) is
        // recovered in place, then escalated (VX-07).
        updateReadAheadNotice()
        if videoConfirmed {
            if await checkWrongLength() { return }
            checkNeverRendered()
            checkPostConfirmStall()
            return
        }

        await checkUnconfirmedSource(newState, backend: backend)
    }

    /// A hard failure, or a source that never started (an expired URL hangs in loading/buffering) → the shared
    /// session's ladder. How long a source gets to start scales with what's behind it
    /// (`PlaybackSession.startDeadline`): with nothing to move on to, waiting beats declaring the only source dead.
    /// It never produced confirmed video (post-confirm stalls are handled via VX-07 and are NOT marked dead), and
    /// condemning stays limited to releases the debrid already holds.
    private func checkUnconfirmedSource(_ newState: PlaybackState, backend: any PlayerBackend) async {
        if PlaybackFallback.shouldFallback(on: newState) {
            await sourceFailed(stage: "failed", failure: backend.failure)
        } else if playbackSession.hasTimedOutStarting(state: newState, started: false,
                                                      elapsed: Date().timeIntervalSince(loadStartedAt)) {
            await apply(playbackSession.startTimedOut(), after: "source \(index) never started")
        }
    }

    /// Auto-skip the current segment once, when the setting is on — called from the progress pump.
    ///
    /// `canAutoSkip` is the extra bar: SkipDB answers some releases with the reference encode's times
    /// unadjusted, because the runtime it was given was too far off to shift them. Those are worth a Skip
    /// button, but jumping to them unasked would land the viewer in the wrong place with no way to know
    /// why — so they offer, and do not act.
    ///
    /// It waits through a visible countdown (`AutoSkipPolicy`), so the viewer can cancel a bad boundary before it
    /// acts, and retries a skip the player's own opening scrub undid. The manual transport-bar Skip action remains
    /// available throughout.
    func maybeAutoSkip(now: ContinuousClock.Instant = .now) {
        let output = autoSkipPolicy.update(active: activeSkip, duration: progress.duration, enabled: autoSkip,
                                           now: now)
        if autoSkipPrompt != output.prompt { autoSkipPrompt = output.prompt }
        guard let skip = output.skip, let segment = activeSkip else { return }
        if output.attempt > 1 {
            log.warning(.player, SkipSegmentDiagnostics.skipAction(
                kind: segment.kind, outcome: .seekUndone, attempt: output.attempt, limit: 3
            ))
        }
        perform(skip, of: segment)
    }
}
