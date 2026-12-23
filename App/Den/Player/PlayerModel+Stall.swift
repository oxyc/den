import DenKit
import Foundation

/// The mid-playback stall ladder (VX-07) — split from `PlayerModel` so that file stays about loading and
/// driving a source, and this stays about deciding when a stream in progress has genuinely failed. The
/// members it reaches are internal rather than private for exactly that split (as with `PlayerModel+Health`).
extension PlayerModel {
    /// A transient toast that auto-dismisses after a few seconds, so a "trying the next source" message
    /// never sticks on screen once a working source is playing (only the latest toast clears itself).
    func showToast(_ message: String) {
        resyncNotice = nil
        toastMessage = message
        toastGeneration += 1
        let gen = toastGeneration
        Task { try? await Task.sleep(for: .seconds(5)); if toastGeneration == gen { toastMessage = nil } }
    }

    /// The ladder's dials, the same on both players.
    static var stallTiming: PlaybackSession.StallTiming { .standard }

    /// How long a source gets to start normally before Den asks the service whether it is even there yet.
    static var queuedProbeDelay: TimeInterval { 20 }

    /// The delivery verdict for the CURRENT source. The judgement itself is `StallPolicy.delivery`;
    /// this only supplies what has been observed.
    func deliveryAssessment(_ reported: PlaybackStall?) -> (fetching: Bool, decodeStarved: Bool) {
        StallPolicy.delivery(reported: reported, arriving: dataArriving,
                             softwareDecode: lastTelemetry?.softwareDecode == true)
    }

    /// Is this file plainly not the title asked for, by its length alone? Acts once, and only ONCE A
    /// PICTURE IS UP — the engine reports `.playing` optimistically at `play()` and publishes a probe
    /// duration before the first frame, so judging earlier means judging a length the demuxer may still be
    /// establishing, and condemning a good release for a fortnight over a reading taken too soon. Returns
    /// whether it acted, so the caller stops.
    func checkWrongLength() async -> Bool {
        guard !lengthChecked else { return false }
        // Judged only in the opening minutes. `expectedRuntime` resolves asynchronously and, for a series,
        // is a REPRESENTATIVE episode length — so a genuinely short episode against a longer listed runtime
        // would otherwise be condemned (and marked dead for a fortnight) twenty minutes into a happy watch.
        // Past the window, whatever is playing is the file the viewer wanted.
        // Measured in WALL CLOCK since this source started, not in playhead position. Absolute position
        // latched the check off instantly on any resume; a playhead DELTA fixed that but went negative the
        // moment someone pressed Play from Start (0 minus a 40-minute baseline), holding the window open
        // for the next 40 minutes — long enough to condemn a genuinely short episode mid-watch. Elapsed
        // time is monotonic and no seek can move it.
        guard Date().timeIntervalSince(loadStartedAt) < Self.lengthCheckWindow else {
            lengthChecked = true
            return false
        }
        guard PlaybackFallback.isWrongLength(duration: progress.duration, state: state,
                                             expectedRuntime: expectedRuntime) else { return false }
        lengthChecked = true
        log.warning(.player, "source \(index) has the wrong runtime for this title — wrong file")
        // Remember it so it's never offered again — but only for a release the debrid already holds. A
        // partially-fetched file probes SHORT, and `videoConfirmed` can be reached on the ten-second
        // backstop with no frame drawn at all, so an uncached release can be condemned for a fortnight
        // over a duration that was only ever a fact about the download.
        if !measurementNeedsPreparation.contains(candidates[index]) {
            onDeadStream?(candidates[index])
        }
        // Say so even with nowhere to go. Gating the whole check on having a next source meant the wrong
        // file simply played, unremarked and un-remembered — the viewer left to work out for themselves
        // why the episode is eight minutes long.
        if let next = fallbackIndex() {
            showToast("That source was the wrong length. Trying the next one…")
            await load(index: next)
        } else {
            showToast("This source isn’t the right length for this title — pick another source.")
        }
        return true
    }

    /// A confirmed stream whose playhead has frozen → the VX-07 recovery ladder: reload in place
    /// (bounded) → next source resuming in place → error. Driven by the 400 ms state watcher, which keeps
    /// ticking even when the progress stream goes silent (the hallmark of a hard stall).
    /// A source whose clock runs while nothing reaches the screen. Every stall rule here watches the
    /// PLAYHEAD, so a stream that advances its position but never renders a frame reads as perfectly
    /// healthy — and the viewer sits in front of a spinner indefinitely, which no other rule will end.
    /// Observed on a cached release that reported a plausible duration, advanced 15s per 15s, and drew
    /// nothing at all.
    ///
    /// Confirmation itself can be earned by a moved playhead alone, so it is not evidence a picture exists.
    /// Audio-only content legitimately never arms the frame flag, so this waits long enough that a slow
    /// first frame is never mistaken for a missing one.
    /// Whether a reported seek still excuses a frozen picture. It does — but not forever.
    ///
    /// Held open-endedly, this re-armed the watchdog on every tick, so an engine that stays in `seeking`
    /// disabled every recovery Den has: observed with the playhead frozen and throughput at 0.0 Mbps for
    /// minutes, no underrun counted, nothing escalated, and the only way out was the remote. Past the
    /// bound it is a stall wearing a seek's clothes.
    private func seekStillExcusesAFrozenPicture(_ reported: PlaybackStall?) -> Bool {
        guard reported == .seeking else {
            seekingSince = nil
            seekGaveUp = false
            return false
        }
        if seekingSince == nil {
            seekRefillBuffer = lastTelemetry?.bufferSeconds ?? 0
            seekRefillGrewAt = Date()
            seekReissues = 0
        }
        let since = seekingSince ?? Date()
        seekingSince = since
        reissueSeekIfRefillStuck()
        guard !StallPolicy.seekStillExcuses(reported, seekingSince: since, now: Date(),
                                            patience: Self.stallTiming.seekPatience) else { return true }
        if !seekGaveUp {
            seekGaveUp = true
            log.warning(.player, "engine has reported `seeking` for over \(Int(Self.stallTiming.seekPatience))s — "
                        + "treating it as a stall rather than waiting further")
        }
        return false
    }

    /// `playingSince` is moved on by every pause (`notePause`), and a source still filling — origin bytes arriving
    /// into a growing buffer — gets the longer bound (`PlaybackSession.hasNoFrame`). The move it makes is a move for
    /// slowness, spent from the session's one budget and only onto a release that fits the measured rate.
    func checkNeverRendered() {
        guard videoConfirmed, !neverRenderedHandled, state == .playing,
              backend?.hasRenderedFirstFrame == false, let playingSince,
              playbackSession.hasNoFrame(elapsed: Date().timeIntervalSince(playingSince)) else { return }
        neverRenderedHandled = true
        guard let next = playbackSession.switchForSpeed() else {
            log.error(.player, "source \(index) plays but never rendered a frame, and no source is left to switch "
                      + "to (\(playbackSession.speedSwitches) switch(es) spent) — the viewer has the source list")
            return
        }
        log.warning(.player, "source \(index) advanced without ever rendering a frame "
                    + "— treating as unplayable, trying the next source")
        showToast("This source isn't showing video — trying another…")
        Task { [weak self] in await self?.load(index: next) }
    }

    func checkPostConfirmStall() {
        // A deliberate pause freezes the playhead legitimately — keep the stall timer anchored to NOW while
        // paused. Otherwise the paused stretch counts as "frozen", and the instant you resume (state no longer
        // .paused) `frozenFor` is the whole pause duration → a false stall fires: reload → "trying the next
        // source", which also drops the restored subtitle. (This runs every 400 ms via the state watcher.)
        if state == .paused { lastAdvanceAt = Date(); return }
        // The engine's own account of what's happening, when it has one. It derives this from state,
        // buffering, seeking and the reader's network phase together, so it can't disagree with itself the
        // way a bitrate reading can — every false stall this ladder produced came from inferring what is
        // stated here. A seek is never a stall, however long the picture sits still.
        let reported = backend?.stall
        if seekStillExcusesAFrozenPicture(reported) { lastAdvanceAt = Date(); return }
        // Not a stall if we're mid-seek or still inside a reload's rebuffer window.
        guard Date() > holdProgressUntil, Date() > stallRecoveringUntil else { return }
        let frozenFor = Date().timeIntervalSince(lastAdvanceAt)
        // What each freeze means is the shared session's (`PlaybackSession.stalled`); this performs it.
        let decision = playbackSession.stalled(
            .init(frozenFor: frozenFor, reported: reported, arriving: dataArriving,
                  softwareDecode: lastTelemetry?.softwareDecode == true, bufferSeconds: lastTelemetry?.bufferSeconds,
                  everRenderedAFrame: everRenderedAFrame, playhead: progress.time, startedAt: effectiveStartAt),
            timing: Self.stallTiming)
        switch decision.step {
        case .watch:
            return
        case .waitOutBufferedFreeze(let first):
            if first {
                log.warning(.player, "picture frozen \(Int(frozenFor))s with "
                            + "\(Int(lastTelemetry?.bufferSeconds ?? 0))s buffered — waiting before reloading or switching")
            }
            return
        case .reload, .next, .end:
            // The run of uninterrupted playback is over, so it stops counting toward proving this source.
            steadyPlaybackSince = nil
            recover(decision, reported: reported, frozenFor: frozenFor)
        }
    }

    /// Perform a confirmed stall's answer: reload in place, escalate to another source, or stop. Split from
    /// `checkPostConfirmStall` so that stays about DETECTING a stall and this about answering one.
    private func recover(_ decision: PlaybackSession.StallDecision, reported: PlaybackStall?, frozenFor: TimeInterval) {
        let decodeStarved = decision.decodeBound
        switch decision.step {
        case .watch, .waitOutBufferedFreeze:
            return
        case .reload(let attempt):
            log.warning(.player, "post-confirm stall (\(Int(frozenFor))s frozen, \(StallPolicy.describe(reported))) — "
                        + "reloading in place (attempt \(attempt))")
            showToast("Reconnecting…")
            stallRecoveringUntil = Date().addingTimeInterval(Self.stallTiming.reloadGrace)
            lastAdvanceAt = Date()   // give the reload time to take effect before re-checking
            let reloadGeneration = generation
            let resumeAt = progress.time
            Task { [weak self] in
                await self?.reloadAfterStall(reloadGeneration: reloadGeneration, resumeAt: resumeAt)
            }
        case .next(let next):
            if decision.marksStalled { StalledSourceStore.remember(currentStreamIdentity) }
            let resumeAt = progress.time
            log.warning(.player, "post-confirm stall \(decodeStarved ? "is decode-bound" : "persists")"
                        + " (\(StallPolicy.describe(reported))) — switching source and preserving progress")
            // Name the actual problem: "stalled" sends you hunting for a network fault that isn't there.
            showToast(decodeStarved ? "This release can’t decode on this Apple TV — trying another…"
                                    : "This source stalled — trying another…")
            Task { [weak self] in await self?.load(index: next, resumeAt: resumeAt) }
        case .end:
            errorMessage = decodeStarved
                ? "This release needs software decoding this Apple TV can’t keep up with. Pick a different source."
                : PlaybackSession.EndReason.stalled.message
        }
    }

    /// Pause because the app is no longer on screen. Distinct from `togglePlayPause` in that it never
    /// RESUMES: leaving the app is not a request to play, and the viewer decides when it starts again.
    func pauseForBackground(background: Bool) {
        log.info(.player, "scene: \(background ? "background" : "inactive")")
        if background { wentToBackground = true }
        guard let backend, case .playing = backend.state else { return }
        state = .paused
        backend.pause()
        emitScrobble(.pause)
        log.info(.player, "paused: the app left the foreground")
    }

    /// Back in front after the background: the backend may have released its pipeline there, so it is reopened,
    /// paused where it was, and the player is still on screen to resume from. Only after a real background — an
    /// inactive moment (a system overlay) releases nothing.
    func returnedToForeground() async {
        guard wentToBackground else { return }
        wentToBackground = false
        guard let backend else { return }
        if hearthRuntime.sessionExpired || isHearthDeliveryExpiring,
           candidates.indices.contains(index),
           hearthPlaybackSources[candidates[index]] != nil {
            hearthRuntime.sessionExpired = false
            log.info(.player, "scene: active again with expired Hearth delivery — renewing in place")
            await load(index: index, resumeAt: progress.time, freshLink: true)
            return
        }
        log.info(.player, "scene: active again — reopening while paused")
        hearthRuntime.appliedSidecarURL = nil
        let outcome = await backend.reopenAfterBackground()
        switch outcome {
        case .reopened:
            applyHearthSubtitleDelivery()
            log.info(.player, "scene: reopen finished outcome=reopened; still paused")
        case .failed:
            log.warning(.player, "scene: reopen finished outcome=failed; still paused")
        }
        state = .paused
    }

    /// Never hand the engine a position past the end. Stored positions and reported durations come from
    /// different places and can disagree — one resume point reached 2535s for a 2530s release, and seeking
    /// past the last frame wedges the engine into a spinner with no way forward.
    func clampedResume(_ requested: TimeInterval?) -> TimeInterval? {
        let clamped = ResumePolicy.clampedResume(requested, duration: progress.duration)
        if let requested, clamped != requested {
            log.warning(.player, "resume point is past the end of the source — starting from the beginning")
        }
        return clamped
    }

    private func reloadAfterStall(reloadGeneration: Int, resumeAt: TimeInterval) async {
        if let hearthPlayback, candidates.indices.contains(index),
           hearthPlaybackSources[candidates[index]] != nil {
            let expired = hearthRuntime.sessionExpired || isHearthDeliveryExpiring
                ? true : await hearthPlayback.heartbeat() == .expired
            guard generation == reloadGeneration else { return }
            if expired {
                log.warning(.player, "Hearth session expired during stall — renewing in place")
                await load(index: index, resumeAt: resumeAt, freshLink: true)
                return
            }
        }
        hearthRuntime.appliedSidecarURL = nil
        _ = await backend?.resync()
        // Re-arm the grace from when the reload actually FINISHED. A reload reopens the remote
        // source and re-probes it, which on a debrid link routinely outlasts the fixed grace — so
        // the watchdog fired again mid-reload, tore down the reload in flight, spent the next rung
        // on another one, and arrived at "switching source" without either attempt ever completing.
        guard generation == reloadGeneration else { return }
        applyHearthSubtitleDelivery()
        stallRecoveringUntil = Date().addingTimeInterval(Self.stallTiming.reloadGrace)
        lastAdvanceAt = Date()
    }
}
