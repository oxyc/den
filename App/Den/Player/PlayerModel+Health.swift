import DenKit
import Foundation

/// Mid-playback slow-stream UI state kept on `PlayerModel` as a single value so per-source reset is one line.
struct SlowStreamPromptState: Equatable {
    /// True once this load has hit a measured speed shortfall or hold, keeping the quick-switch option in the
    /// transport bar and stream picker even after the transient status banner fades.
    var isShort = false
    /// Mid-playback alert when the stream stops/holds because the connection can't keep up with its bitrate.
    var noticePresented = false
    var noticeDismissed = false

    /// How long the picture must wait on a mid-playback shortfall before prompting to switch (if not already held).
    static let promptAfter: TimeInterval = 10
}

/// Playback self-healing driven by the live telemetry snapshots the pump emits — split from `PlayerModel`
/// so the model file stays about *what plays next*, and this stays about *keeping the current stream
/// watchable*. The members it reaches are internal rather than private for exactly that split.
extension PlayerModel {
    func resetHealthState() {
        bufferStatus = nil
        slowStream = SlowStreamPromptState()
        healthUnderruns = 0
        underrunTimes = []
        healthStarved = false
        driftHighSince = nil
        lastAutoResyncAt = Date.distantPast
    }

    /// React to a live health snapshot (from the pump). Conservative — a one-off transient dip does
    /// nothing; only a chronic pattern acts. Two behaviours:
    ///  • repeated buffer underruns on a *confirmed* stream ⇒ the pipe can't sustain this source, so
    ///    switch to another (resuming in place) — ONCE, so it never thrashes.
    ///  • sustained A/V drift ⇒ reload at the current position to re-lock audio↔video (rate-limited).
    func reactToHealth(_ t: PlaybackTelemetry) {
        // Say which pipeline actually took this source, once per load. It decides how every later judgement
        // reads — a frozen picture on the software path is a decoder that can't keep up, on the hardware
        // path it's the link — and it isn't otherwise knowable from Den's own log.
        if lastTelemetry == nil, let software = t.softwareDecode {
            log.info(.player, "source \(index) decoding via \(software ? "SOFTWARE (no hardware decoder)" : "hardware")")
            // Remember it. The addon's codec tag is the only thing available BEFORE playing and is often
            // missing entirely — this release reported none — so without recording the engine's verdict
            // there is no way to warn about the next encounter, or to rank it any lower.
            if software { SoftwareDecodeStore.remember(currentStreamIdentity) }
        }
        lastTelemetry = t   // latest snapshot for the stall watchdog (distinguishes a dry pipe from a slow buffer)
        playbackSession.sample(originBytes: t.originBytes, bufferSeconds: t.bufferSeconds,
                               playedMbps: t.playedBitrateMbps, at: ProcessInfo.processInfo.systemUptime)
        measureStartupDelivery(t)
        noteRenderProgress()
        reportFrozenWhileFetching(t)
        // Several rules guard on `duration > 0` and quietly do nothing without it: natural end-of-playback
        // (so no auto-advance and no watched mark), resume position, and scrubbing. Sources have been seen
        // confirming playback at 0s, so say whether it ever arrives.
        if !durationSeen, progress.duration > 0 {
            durationSeen = true
            log.info(.player, "source \(index) duration resolved")
        }
        let dry = (t.bufferSeconds ?? .greatestFiniteMagnitude) < 0.5
        if PlaybackFallback.countsAsUnderrun(bufferSeconds: t.bufferSeconds,
                                             alreadyStarved: healthStarved,
                                             sinceSeek: Date().timeIntervalSince(lastSeekAt),
                                             seekGrace: Self.seekSettleGrace) {
            healthStarved = true
            healthUnderruns += 1
            // Counted in a window, not over the source's life: four dips spread across a two-hour film say
            // nothing about whether the link can carry it, and used to retire a release that was coping.
            underrunTimes = PlaybackFallback.recentUnderruns(underrunTimes + [Date()], now: Date())
            recordDeliveryCeiling()
            // One budget for every move made for slowness (`PlaybackSession.switchForSpeed`), so this, the
            // stall ladder and the no-frame check can't add up to a walk down the list.
            if videoConfirmed, underrunTimes.count >= 4, let next = playbackSession.switchForSpeed() {
                log.warning(.player, "source \(index) keeps buffering (\(underrunTimes.count)× in 10 min) — "
                            + "switching to a lighter source")
                showToast("This source keeps buffering — trying a lighter one…")
                let resumeAt = progress.time
                Task { [weak self] in await self?.load(index: next, resumeAt: resumeAt) }
            }
        } else if !dry {
            healthStarved = false
        }
        holdToBuffer(t)
        updateBufferStatus(t)

        // A/V sync: audio leading video is noticeable by ~45ms, annoying by ~100ms. Act on clearly-past-
        // that drift, but only when it's SUSTAINED (a seek causes a momentary gap the engine self-heals),
        // and rate-limited (a resync is a brief rebuffer, so don't churn).
        let drift = abs(t.avSyncGapMs ?? 0)
        if drift > 120 {
            let since = driftHighSince ?? Date()
            driftHighSince = since
            if Date().timeIntervalSince(since) > 2, Date().timeIntervalSince(lastAutoResyncAt) > 60 {
                lastAutoResyncAt = Date()
                log.warning(.player, "A/V drift \(Int(drift)) ms sustained — auto re-syncing")
                showToast("Re-syncing audio…")
                Task { [weak self] in _ = await self?.backend?.resync() }
            }
        } else if drift < 50 {
            driftHighSince = nil   // hysteresis: only re-arm after it clearly recovers
        }
    }

    /// The state behind a picture that has stopped while bytes keep pouring in.
    ///
    /// Observed on device: the playhead sat at exactly 10s for six minutes while the engine pulled
    /// 40-110 Mbps — roughly 3 GB — and then dropped to 0 Mbps with the picture still frozen. Every rule
    /// Den has read that as healthy: bytes were arriving, no underrun was counted, and the release needed
    /// only 7 Mbps. The one thing the log could not say was what the ENGINE thought it was doing.
    ///
    /// So state it, once every `frozenReportInterval`: the engine's own phase, whether it believes a frame
    /// has been drawn, which decoder took the source, how much buffer it claims, and where the playhead is
    /// stuck. That set distinguishes a decoder that has given up from a producer that never advanced from
    /// a clock that never armed — which is three different bugs wearing the same symptom.
    private func reportFrozenWhileFetching(_ t: PlaybackTelemetry) {
        let arriving = (t.bitrateMbps ?? 0) > 0.5 || (t.throughputMbps ?? 0) > 0.5
        let frozenFor = Date().timeIntervalSince(playheadMovedAt)
        guard videoConfirmed, state != .paused, arriving, frozenFor > Self.frozenReportAfter,
              Date().timeIntervalSince(lastFrozenReportAt) > Self.frozenReportInterval else { return }
        lastFrozenReportAt = Date()
        log.warning(.player, "⚠︎ fetching but not playing — \(Int(frozenFor))s frozen · "
                    + "\(StallPolicy.describe(backend?.stall)) "
                    + "· frame=\(backend?.hasRenderedFirstFrame.map(String.init) ?? "nil") "
                    + "· everDrew=\(everRenderedAFrame) "
                    + "· decode=\(t.softwareDecode.map { $0 ? "software" : "hardware" } ?? "?") "
                    + "· buf=\(t.bufferSeconds.map { String(format: "%.1fs", $0) } ?? "none") "
                    + "· bitrate=\(t.bitrateMbps.map { String(format: "%.1f", $0) } ?? "—") "
                    + "· dropped=\(t.droppedFrames.map(String.init) ?? "—") "
                    + "· needs=\(requiredMbps.map { String(format: "%.1f Mbps", $0) } ?? "?")")
        // The engine's own account, separately: it names the decoder actually serving the session and the
        // phase it believes it is in, which is the half Den cannot infer.
        if let aether = backend as? AetherBackend {
            log.warning(.player, "⚠︎ engine says: \(aether.engineSummary)")
        }
    }

    /// What the viewer is told about delivery: seconds held ahead while the picture waits, and the ORIGIN's rate
    /// against the release's whenever it is short (`PlaybackSession.bufferStatus`). The rate is the engine's origin
    /// byte count, never `throughputMbps`, which on the native path measures Aether's own loopback (it read
    /// 1800–2000 Mbps while the buffer drained). Written only on a change: the view observes it, and this runs on
    /// every telemetry tick.
    func updateBufferStatus(_ t: PlaybackTelemetry) {
        let waiting = state != .paused && Date().timeIntervalSince(playheadMovedAt) >= Self.waitingAfter
        let status = playbackSession.bufferStatus(bufferSeconds: t.bufferSeconds, waiting: waiting,
                                                  paused: state == .paused,
                                                  softwareDecode: t.softwareDecode == true,
                                                  duration: progress.duration, position: progress.time,
                                                  at: ProcessInfo.processInfo.systemUptime)
        if status != bufferStatus {
            if let shortfall = status?.shortfall, bufferStatus?.shortfall == nil {
                log.info(.player, "source \(index) short: origin delivering \(shortfall.arrivingMbps) Mbps, "
                         + "release needs \(shortfall.neededMbps) Mbps")
            }
            bufferStatus = status
        }
        if !slowStream.isShort, status?.shortfall != nil || status?.holding == true || playbackSession.loadIsShort {
            slowStream.isShort = true
        }
        updateSlowStreamNotice(waiting: waiting, status: status)
    }

    /// Known runtime for bitrate sizing: the player's resolved duration once probed, else the route's runtime.
    var effectiveRuntime: TimeInterval? {
        progress.duration > 0 ? progress.duration : expectedRuntime
    }

    /// The connection speed constraint measured on this link, combining the session's planned ceiling with any active
    /// shortfall reading. nil when the link has shown no speed limit.
    var measuredLinkMbps: Double? {
        let live: Double? = bufferStatus?.shortfall.map { shortfall in
            playbackSession.arrivingMbps ?? Double(shortfall.arrivingMbps)
        }
        return [playbackSession.planningMbps, live].compactMap { $0 }.min()
    }

    /// The smaller release offered while this one can't keep up: the best ready one that fits the measured rate, else
    /// the smallest real step down (`PlaybackSession.suggestedAlternative`).
    func smallerAlternative() -> (index: Int, bytes: Int)? {
        let live: Double? = bufferStatus?.shortfall.map { shortfall in
            playbackSession.arrivingMbps ?? Double(shortfall.arrivingMbps)
        }
        guard let pick = playbackSession.suggestedAlternative(liveMbps: live),
              let bytes = sizes[candidates[pick]] else { return nil }
        return (pick, bytes)
    }

    /// Quick-switch target surfaced in the transport bar and picker once this load has fallen short of its bitrate.
    var speedSwitchSuggestion: (index: Int, bytes: Int)? {
        slowStream.isShort ? smallerAlternative() : nil
    }

    /// Switch to a smaller release instead of waiting out a slow one, keeping the current playback position.
    func playSmallerSource(_ target: Int) async {
        log.info(.player, "viewer chose a smaller release (\(target))")
        slowStream.noticePresented = false
        playbackSession.viewerChosen.insert(target)
        let resumeAt = progress.time > 0 ? progress.time : nil
        await load(index: target, resumeAt: resumeAt)
    }

    /// Surface an actionable mid-playback switch prompt when Den pauses to buffer a release the link can't keep up
    /// with, or when a shortfall keeps the picture waiting past `SlowStreamPromptState.promptAfter`.
    private func updateSlowStreamNotice(waiting: Bool, status: PlaybackSession.BufferStatus?) {
        let waitingOnShortfall = waiting && status?.shortfall != nil
            && Date().timeIntervalSince(playheadMovedAt) >= SlowStreamPromptState.promptAfter
        let shouldShow = videoConfirmed && !slowStream.noticeDismissed
            && (status?.holding == true || waitingOnShortfall)
            && smallerAlternative() != nil
        if shouldShow != slowStream.noticePresented {
            slowStream.noticePresented = shouldShow
        }
    }

    /// After an underrun on a link a little short of the release, pause until the lead covers the shortfall, then
    /// play on (`PlaybackSession.holdToBuffer`). The engine is paused directly rather than through `pause()`: it is
    /// not the viewer's pause, so nothing is scrobbled, and a paused engine is never judged a stall. The viewer's
    /// own play or pause ends the hold (`PlayerModel+Transport`).
    private func holdToBuffer(_ t: PlaybackTelemetry) {
        let step = playbackSession.holdToBuffer(bufferSeconds: t.bufferSeconds, enginePaused: state == .paused,
                                                started: videoConfirmed, softwareDecode: t.softwareDecode == true,
                                                duration: progress.duration, position: progress.time,
                                                at: ProcessInfo.processInfo.systemUptime)
        switch step {
        case .none:
            return
        case .begin(let target):
            log.info(.player, "source \(index) ran dry on a short link — holding until \(Int(target.rounded(.up)))s "
                     + "are buffered")
            backend?.pause()
        case .release:
            log.info(.player, "source \(index) hold over with \(Int(t.bufferSeconds ?? 0))s buffered — playing on")
            backend?.play()
        }
    }

    /// What the origin delivered in this source's first seconds, judged once by the shared session
    /// (`PlaybackSession.originDelivered`). A shortfall is what every later automatic move plans with, and is
    /// remembered so the next play does too. A pause holds the judgement off (`paused:`), so it never reads as a slow
    /// link.
    private func measureStartupDelivery(_ t: PlaybackTelemetry) {
        guard let measured = playbackSession.originDelivered(bytes: t.originBytes,
                                                             at: ProcessInfo.processInfo.systemUptime,
                                                             duration: progress.duration,
                                                             paused: state == .paused) else { return }
        log.info(.player, "source \(index) origin delivered \(String(format: "%.1f", measured)) Mbps in its first "
                 + "\(Int(DeliveryRate.startupWindow))s; it needs \(requiredMbps.map { String(format: "%.1f", $0) } ?? "?") Mbps")
        DeliveryRateStore.record(
            measured,
            mode: .init(needsPreparation: measurementNeedsPreparation.contains(candidates[index]))
        )
        // Far too slow to catch up by buffering: move once, to the best release that plays through at this rate,
        // rather than waiting for the stalls and switching blindly.
        guard let next = playbackSession.shortfallSwitch(measured: measured, duration: progress.duration) else { return }
        log.warning(.player, "source \(index) can't be carried at this rate — switching once to source \(next), "
                    + "which fits it")
        showToast("This release needs a faster connection — switching to one that fits…")
        // Before a picture, the load's own resume floor (the Continue Watching point) still applies.
        let resumeAt = videoConfirmed ? progress.time : nil
        Task { [weak self] in await self?.load(index: next, resumeAt: resumeAt) }
    }

    /// Track whether a picture was ever drawn.
    private func noteRenderProgress() {
        if backend?.hasRenderedFirstFrame == true, !everRenderedAFrame {
            everRenderedAFrame = true
            // It played. Clear any mark from a previous failure — a release that works now is not one to
            // keep punishing, and this is the only way a wrong mark clears before it expires.
            StalledSourceStore.forget(currentStreamIdentity)
        }
    }

    /// Learn what this link can sustain, from the file that just failed to sustain it.
    ///
    /// The first version recorded `throughputMbps` at the moment of starvation, on the reasoning that a dry
    /// buffer means the player is pulling flat out. On this engine that field measures the LOOPBACK between
    /// the engine and its own reader — it read 1800-2000 Mbps while the buffer emptied — so it would have
    /// learned a two-gigabit ceiling and constrained nothing, ever.
    ///
    /// What is trustworthy is the release's own bitrate (`requiredMbps`), never measured through the loopback. A
    /// file that repeatedly drains the buffer is, by demonstration, above what this link sustains — so the ceiling
    /// goes just below it. Only from the SECOND underrun, since one dip can be a blip rather than a verdict.
    private func recordDeliveryCeiling() {
        guard healthUnderruns >= 2, let fileMbps = requiredMbps else { return }
        DeliveryRateStore.record(
            fileMbps * 0.8,
            mode: .init(needsPreparation: measurementNeedsPreparation.contains(candidates[index]))
        )
    }
}
