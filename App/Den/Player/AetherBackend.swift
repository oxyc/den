import AetherEngine
import AVFoundation
import Combine
import DenKit
import Foundation

extension AetherEngine {
    /// Load an addon's subtitle file as `OriginRoutes` says: at den-subtitles' LAN address at home, and away
    /// with the Cloudflare Access token its public name needs. The engine fetches the file itself, so it goes
    /// round the app's routed HTTP client.
    func selectRoutedSidecar(url: URL) {
        let (url, routedHeaders) = OriginRoutes.shared.routed(url)
        var headers = routedHeaders ?? [:]
        // The engine performs this fetch itself, below DenKit's HTTP client, so attach the same
        // correlation header addon requests normally receive here at the hand-off boundary.
        headers["X-Request-Id"] = UUID().uuidString
        selectSidecarSubtitle(url: url, httpHeaders: headers)
    }
}

/// **AetherEngine** universal engine for the `.universal` route (MKV/AVI/TS/WebM/FLV + unknown):
/// FFmpeg demuxes, VideoToolbox hardware-decodes, AVPlayer renders. A single media core (no
/// second framework core to co-link, so the V2-26 co-link crash class can't recur) with true
/// Dolby Vision / Atmos through VideoToolbox. Native `startPosition` and `httpHeaders`
/// (addon proxyHeaders, V2-03) — no deferred-seek / option-string workarounds.
///
/// AetherEngine's engine type is main-actor-affine; this backend is nonisolated to satisfy
/// the `PlayerBackend` seam and reaches the engine via `MainActor.assumeIsolated` — safe
/// because `PlayerModel` (the only caller) is itself `@MainActor`.
final class AetherBackend: PlayerBackend, @unchecked Sendable {
    let kind = EngineKind.universal

    /// Exposed so the player screen can render with `AetherPlayerSurface(engine:)`.
    let engine: AetherEngine

    /// Ordered audio-language preference (the language being heard, the user's preferred dub, then the title's
    /// original language). Set by `PlayerModel` before every load. When non-empty the engine resolves the
    /// first-frame audio track from its single probe (AetherEngine #72) — so the right language plays
    /// immediately, instead of a post-playback `selectAudioTrack` that rebuilds the whole pipeline (a visible
    /// rebuffer). Written on the main actor before each `load`, and read by that load.
    nonisolated(unsafe) var preferredAudioLanguages: [String] = []
    /// Fixed before each load for Aether's load-time native rendition ordering. A manual subtitle change
    /// applies to Den immediately and becomes the preferred native rendition on the next source load.
    nonisolated(unsafe) var preferredSubtitleLanguages: [String] = []
    /// The forward window for the next load (`PlaybackSession.readAheadSegments`), set by `PlayerModel` with the
    /// language order.
    nonisolated(unsafe) var forwardBufferSegments = DenAetherLoadOptions.forwardBufferSegments

    /// Bound the demux probe so the initial open doesn't read up to the engine's 50 MB / 60 s default before
    /// the first frame — the single biggest time-to-first-frame cost on a slow remote/CDN source (#68). This
    /// fails OPEN: an over-tight budget never errors, it risks a late-resolving *sparse* track being missed
    /// (a sparse PGS/bitmap track; dense video+audio resolve in the first few MB), so
    /// the cap stays conservative — well under the default, not minimal. Tune down only with device testing.
    /// How far the engine may read ahead of the playhead, in ~4s segments. The default is 10 (~40s), which
    /// a remote CDN source can empty: delivery here arrives in bursts of 20-40 Mbps separated by gaps of nearly
    /// nothing, so a 14 Mbps release drained the buffer and stalled about every two minutes even though the
    /// average rate was adequate. ~10 minutes of runway rides those gaps out.
    ///
    /// 150 is the last value that keeps the engine's conservative 2 GiB retention cap; past it the bound
    /// becomes a quarter of the tmp volume's free space instead. The cache is on DISK, not in memory, so
    /// this costs storage rather than the app's jetsam headroom.
    /// Whether TrueHD / DTS / DTS-HD are bridged to lossless FLAC in their own layout (7.1 kept) rather than
    /// to EAC3 5.1. FLAC reaches the sink as multichannel PCM, which an AVR takes and a soundbar that only
    /// decodes Dolby bitstreams may downmix to stereo, so it is used only on a route that reports eight
    /// channels. Six would not do: tvOS can re-encode PCM to Dolby Digital 5.1 for a bitstream-only sink, so
    /// a six-channel route may not take PCM at all. Atmos objects survive neither bridge.
    static var bridgesLosslessly: Bool { AVAudioSession.sharedInstance().maximumOutputNumberOfChannels >= 8 }

    // AetherEngine exports its own `PlaybackState` / `PlaybackProgress`, so the DenKit seam
    // types go through the `Den…` aliases (see PlayerSeamAliases.swift) to stay unambiguous.
    private nonisolated(unsafe) var continuation: AsyncStream<DenPlaybackProgress>.Continuation?
    private nonisolated(unsafe) var pollTask: Task<Void, Never>?
    /// Set when the engine takes its software-path rebuild (AE#561), until that path shows a frame. Scoped to one
    /// load: this backend is reused across fallbacks, and a switch must never cover the release that replaced it.
    private nonisolated(unsafe) var decoderSwitch = DecoderSwitchPresentation()
    private nonisolated(unsafe) var escalations: AnyCancellable?
    /// When the engine's current startup passed each of its checkpoints (#361), for the start-phases line.
    /// Written by the `startupProgress` sink, which the main-actor engine publishes on the main thread.
    private nonisolated(unsafe) var startupMarks: [StartupCheckpoint: ContinuousClock.Instant] = [:]
    private nonisolated(unsafe) var startupGeneration: UInt64?
    private nonisolated(unsafe) var startupWatch: AnyCancellable?

    /// Throws when the engine refuses to initialise. There is no second engine to fall back to, so
    /// nothing can play — but that is a message on the player screen, not a reason to kill the app
    /// out from under someone browsing.
    @MainActor
    init() throws {
        engine = try AetherEngine()
        startupWatch = engine.$startupProgress.sink { [weak self] progress in
            guard let self, let progress else { return }
            if progress.generation != startupGeneration {
                startupGeneration = progress.generation
                startupMarks = [:]
            }
            if startupMarks[progress.checkpoint] == nil { startupMarks[progress.checkpoint] = .now }
        }
    }

    /// When the engine's current startup reached `checkpoint`. A path that skips a checkpoint credits it with
    /// the next one it reaches (`StartupCheckpoint`), so the earliest mark at or past it is the answer.
    func reached(_ checkpoint: StartupCheckpoint) -> ContinuousClock.Instant? {
        MainActor.assumeIsolated {
            startupMarks.filter { $0.key >= checkpoint }.values.min()
        }
    }

    /// On a video load the engine writes its display criteria before it records `routed`, overwriting any Den
    /// wrote, and from then on `stop()` resets them. The routes that reach `routed` without that write are the
    /// remote-HLS bypass and an audio-only file; Den presets neither (`DisplayCriteriaPreset` skips playlists
    /// and anything not described as HDR video).
    func decidedDisplayCriteria(since: ContinuousClock.Instant) -> Bool {
        reached(.routed).map { $0 >= since } ?? false
    }

    /// Between the engine taking the rebuild and the software path's first frame, the native item AVKit holds
    /// is the refused one, and AVKit draws its failure glyph over it. Cleared for good by the first software
    /// frame, or by the session failing or ending, so the cover can never outstay the switch.
    var isSwitchingDecoder: Bool {
        MainActor.assumeIsolated {
            let settled: Bool
            switch engine.state {
            case .error, .idle, .ended: settled = true
            default: settled = engine.videoRoute == .software && engine.hasFirstFrameReadyForDisplay
            }
            return decoderSwitch.isSwitching(settled: settled)
        }
    }

    // Do not ask `AVPlayer.timeControlStatus` from this 120 ms watchdog poll. AetherEngine's native host
    // observes that transport property and reconciles external AVKit controls into `engine.state`; reading
    // the published state here preserves pause handling without another synchronous AVFoundation call.
    var state: DenPlaybackState {
        MainActor.assumeIsolated {
            switch engine.state {
            case .idle: return .idle
            case .loading: return .loading
            case .playing: return .playing
            case .paused: return .paused
            case .seeking: return .playing      // transient — not a buffering spinner
            case .ended: return .ended
            case .error(let message): return .failed(message)
            }
        }
    }

    /// What the engine says it is doing, in one line, for a diagnostic that has to explain a frozen
    /// picture. Not part of `PlaybackTelemetry` because it is prose for a human, not a measurement.
    var engineSummary: String {
        MainActor.assumeIsolated {
            "decoder=\(engine.activeVideoDecoder ?? "?")"
                + " audio=\(engine.activeAudioDecoder ?? "?")"
                + " backend=\(String(describing: engine.playbackBackend))"
                + " phase=\(String(describing: engine.playbackPhase))"
                + " buffering=\(engine.isBuffering) seeking=\(engine.isSeeking)"
        }
    }

    func progress() -> AsyncStream<DenPlaybackProgress> {
        AsyncStream { continuation in
            MainActor.assumeIsolated {
                self.continuation = continuation
                self.startPolling()
            }
        }
    }

    @discardableResult
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        do {
            try await loadOnMain(url: url, headers: headers, startAt: startAt)
            return true   // loading started; playability may still fail async
        } catch is CancellationError {
            return false  // caller moved on (new selection / teardown) — not a real open failure
        } catch {
            // Surface AetherEngine's actual open error — without it "failed to open" is a black box
            // (redirect not followed, HTTP status, unsupported container, network). host+scheme only:
            // never log the full stream URL (it can embed a credential).
            DenLog.shared.error(.player,
                "AetherEngine open failed [\(url.scheme ?? "?")://\(url.host ?? "?")]: "
                + "\((error as NSError).domain)#\((error as NSError).code) \(error.localizedDescription)")
            // `load` is nonisolated, so this catch resumes off the main actor — but `continuation` is
            // main-actor-owned (written by `stop()`/`progress()`). Finish it ON the main actor to avoid a
            // data race with a concurrent teardown (`assumeIsolated` here would trap, being off-main).
            await MainActor.run { self.continuation?.finish(); self.continuation = nil }
            return false  // couldn't open → caller falls back, never calls play() on dead media
        }
    }

    func play() {
        MainActor.assumeIsolated {
            DenLog.shared.info(.player, "Den backend -> AetherEngine play")
            engine.play()
        }
    }
    func pause() {
        MainActor.assumeIsolated {
            DenLog.shared.info(.player, "Den backend -> AetherEngine pause")
            engine.pause()
        }
    }

    func stop() {
        MainActor.assumeIsolated {
            endDecoderSwitchSession()
            pollTask?.cancel()
            pollTask = nil
            engine.stop()
            continuation?.finish()
            continuation = nil
        }
    }

    /// Final screen dismissal uses DenKit's two-phase AVPlayer retirement. Source fallback and episode handoff
    /// continue to use synchronous `stop()` because they reuse this backend immediately.
    func retireForDismissal(
        id: UUID = UUID(),
        playerOverride: AVPlayer? = nil,
        retirementQueue: AVPlayerRetirementQueue = .shared
    ) {
        MainActor.assumeIsolated {
            endDecoderSwitchSession()
            pollTask?.cancel()
            pollTask = nil
            engine.pause()
            continuation?.finish()
            continuation = nil
            let player = playerOverride ?? engine.currentAVPlayer
            retirementQueue.retire(id: id, player: player) { [engine] in
                engine.stop()
            }
        }
    }

    func seek(to time: TimeInterval) async { await seekOnMain(time) }

    /// On tvOS the engine releases its video pipeline whenever the app enters the background (a decode session
    /// carried through a suspension can wedge mediaserverd), and its contract is that the host reopens it on
    /// return. Den never did, so a paused player came back with nothing behind it. Reopened paused: coming back
    /// is not a request to play.
    func reopenAfterBackground() async -> PlaybackReopenOutcome { await reopenOnMain() }

    @MainActor
    private func reopenOnMain() async -> PlaybackReopenOutcome {
        do {
            try await engine.reloadAtCurrentPosition { $0.autoplay = false }
            return .reopened
        } catch {
            return .failed
        }
    }

    // V2-20 — real track pickers off AetherEngine's track lists. MediaTrack.id is the engine's
    // own TrackInfo.id (what `selectAudio/SubtitleTrack(index:)` expects), not an array offset.
    var audioTracks: [DenMediaTrack] {
        MainActor.assumeIsolated {
            engine.audioTracks.map {
                DenMediaTrack(
                    id: $0.id, kind: .audio, label: Self.label($0), languageCode: $0.language,
                    isCommentary: $0.isCommentary, isDefault: $0.isDefault,
                    isAtmos: $0.isAtmos, channels: $0.channels
                )
            }
        }
    }
    var subtitleTracks: [DenMediaTrack] {
        MainActor.assumeIsolated {
            engine.subtitleTracks.map {
                DenMediaTrack(
                    id: $0.id, kind: .subtitle, label: Self.label($0), languageCode: $0.language,
                    isForced: $0.isForced, isHearingImpaired: $0.isHearingImpaired,
                    isCommentary: $0.isCommentary, isDefault: $0.isDefault
                )
            }
        }
    }
    func selectTrack(_ track: DenMediaTrack) {
        MainActor.assumeIsolated {
            switch track.kind {
            case .audio: engine.selectAudioTrack(index: track.id)
            case .subtitle: engine.selectSubtitleTrack(index: track.id)
            }
        }
    }

    /// Add an external subtitle file (e.g. an OpenSubtitles .srt) as a sidecar and select it.
    func addSubtitle(url: URL) {
        MainActor.assumeIsolated { engine.selectRoutedSidecar(url: url) }
    }

    /// Route Hearth sidecars on Den's own service hosts (so away-from-home Access/member headers attach),
    /// while leaving third-party CDN URLs untouched.
    func addHearthSubtitle(url: URL) {
        MainActor.assumeIsolated {
            if OriginRoutes.shared.isDenService(url) {
                engine.selectRoutedSidecar(url: url)
            } else {
                engine.selectSidecarSubtitle(url: url, httpHeaders: [:])
            }
        }
    }

    /// Turn subtitles off (the picker's "Off" row).
    func clearSubtitle() {
        MainActor.assumeIsolated { engine.clearSubtitle() }
    }

    /// Whether a frame has actually reached the screen (#315). The engine's own answer to the question the
    /// app previously inferred by watching the playhead move: `.playing` is set optimistically at `play()`,
    /// so everything downstream that trusted it was reasoning about a stream that had shown nothing yet.
    var hasRenderedFirstFrame: Bool? {
        MainActor.assumeIsolated { engine.hasFirstFrameReadyForDisplay }
    }

    /// Why playback isn't advancing, straight from the engine's own `playbackPhase` — which it derives from
    /// state + isBuffering + isSeeking + the reader's network phase, so it can't desync from them. This is
    /// the signal the stall ladder used to guess at from a bitrate reading.
    var stall: PlaybackStall? {
        MainActor.assumeIsolated {
            switch engine.playbackPhase {
            case .seeking: return .seeking
            case .rebuffering: return .rebuffering
            case .stalled: return .reconnecting
            case .playing, .paused, .ended: return PlaybackStall.none
            // NOT "playing normally". The engine's phase precedence puts `.error` and `.loading` ABOVE
            // stalled/rebuffering, so a hard mid-playback error arrives here — and reporting it as normal
            // playback made the ladder call a dead link a decoder problem on any software-decoded release.
            // No verdict is the honest answer; the caller falls back to measuring.
            case .idle, .loading, .error: return nil
            }
        }
    }

    /// The engine's own classification of the failure (#376), so the caller can tell a rate limit or an
    /// expired link from a dead release instead of reading one message string for all of them.
    var failure: PlaybackFailure? {
        MainActor.assumeIsolated {
            engine.errorInfo.map {
                PlaybackFailure(kind: $0.kind.rawValue, code: $0.underlyingCode, domain: $0.underlyingDomain)
            }
        }
    }

    /// Re-lock audio to video by reloading the demuxer at the current position — the manual "Resync"
    /// audio-menu action and PlayerModel's automatic recovery on sustained drift.
    func resync() async -> PlayerResyncOutcome { await reloadOnMain() }

    @MainActor
    private func reloadOnMain() async -> PlayerResyncOutcome {
        do {
            try await engine.reloadAtCurrentPosition()
            return .succeeded
        } catch is CancellationError {
            return .cancelled
        } catch {
            let nsError = error as NSError
            DenLog.shared.error(.player, "A/V re-sync failed: \(nsError.domain)#\(nsError.code) "
                                + error.localizedDescription)
            if case .error = engine.state { return .failed(terminal: true) }
            return .failed(terminal: false)
        }
    }

    /// A health snapshot from AetherEngine's live telemetry, for diagnostic logging (V2 "why did it
    /// hitch?"). nil before the sampler produces its first reading.
    func telemetry() -> PlaybackTelemetry? {
        MainActor.assumeIsolated {
            guard let t = engine.liveTelemetry else { return nil }
            return PlaybackTelemetry(
                engine: "AetherEngine",
                bitrateMbps: t.instantBitrateMbps ?? t.averageBitrateMbps,
                throughputMbps: t.networkThroughputMbps,
                bufferSeconds: t.forwardBufferSeconds,
                droppedFrames: t.droppedFrameCount,
                producerRestarts: t.producerRestartCount,
                avSyncGapMs: t.avSyncGapMs,
                audioBridging: t.audioBridgeLiveBytes > 0,
                // `videoRoute`, not `playbackBackend`: it reports the pipeline actually serving the session
                // INCLUDING reroutes the host never asked for, so a file that landed on dav1d/libavcodec
                // for a reason nobody chose still reads as software. That is the difference between a
                // stream arriving slowly and one whose frames can't be produced fast enough.
                softwareDecode: engine.videoRoute == .software,
                originBytes: engine.videoRoute == .remoteBypass ? nil : t.demuxerBytesFetched,
                playedBitrateMbps: t.averageBitrateMbps
            )
        }
    }

    // MARK: - Helpers (MainActor)

    @MainActor
    private func loadOnMain(url: URL, headers: [String: String]?, startAt: TimeInterval) async throws {
        beginDecoderSwitchSession()
        let channels = AVAudioSession.sharedInstance().maximumOutputNumberOfChannels
        let bridge: AudioBridgeMode = Self.bridgesLosslessly ? .lossless : .surroundCompat
        DenLog.shared.info(.player, "audio route: \(channels) channels, bridge \(bridge.rawValue)")
        var options = Self.loadOptions(headers: headers, bridge: bridge,
                                       preferredAudioLanguages: preferredAudioLanguages,
                                       preferredSubtitleLanguages: preferredSubtitleLanguages,
                                       progressiveSegments: !PlaybackFlags.progressiveSegmentsDisabled,
                                       forwardBufferSegments: forwardBufferSegments)
        options.serveIFramePlaylist = !PlaybackFlags.seekPreviewsDisabled
            && !UserDefaults.standard.bool(forKey: "den.disableSeekPreviews")
        if PlaybackFlags.softwareVideo {
            options.preferredDecodePath = .software
        }
        try await engine.load(url: url, startPosition: startAt, options: options)
    }

    /// A new load takes a new decoder-switch token; an escalation queued by the load it replaces is rejected.
    @MainActor
    private func beginDecoderSwitchSession() {
        escalations?.cancel()
        let session = decoderSwitch.replaceSession()
        escalations = engine.softwarePathEscalations.sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.decoderSwitch.beginSwitch(for: session) else { return }
                DenLog.shared.info(.player, "engine is switching to its software decoder after a decode failure")
            }
        }
    }

    /// Stop and dismissal retire the current load's switch synchronously.
    @MainActor
    private func endDecoderSwitchSession() {
        escalations?.cancel()
        escalations = nil
        decoderSwitch.replaceSession()
    }

    /// The engine options every load starts from.
    ///
    /// `progressiveSegmentDelivery` serves each loopback segment while it is being written, a fragment
    /// about every half second, instead of after its cut. Over a remote CDN a 4K segment is 10-24 MB and
    /// its production can run near real time (a flat MP4 whose subtitle tracks each sit in their own byte
    /// range sends the producer on a side fetch per track, AE#909). Served whole, AVPlayer then
    /// gets no byte of the first segment for seconds: it waits to minimise stalls, the engine's
    /// readiness gate reads the silence as a cold DV park and reloads the master, and a later segment
    /// trips AVPlayer's own "No response for media file" (-12889) into a -15628 stall. Served
    /// progressively, bytes flow from the first fragment on.
    nonisolated static func loadOptions(headers: [String: String]?, bridge: AudioBridgeMode,
                                        preferredAudioLanguages: [String],
                                        preferredSubtitleLanguages: [String],
                                        progressiveSegments: Bool,
                                        forwardBufferSegments: Int = DenAetherLoadOptions.forwardBufferSegments)
        -> LoadOptions {
        DenAetherLoadOptions.make(
            headers: headers,
            bridge: bridge,
            preferredAudioLanguages: preferredAudioLanguages,
            preferredSubtitleLanguages: preferredSubtitleLanguages,
            progressiveSegments: progressiveSegments,
            forwardBufferSegments: forwardBufferSegments
        )
    }

    @MainActor
    private func seekOnMain(_ time: TimeInterval) async { await engine.seek(to: time) }

    @MainActor
    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let time = self.engine.clock.currentTime
                let duration = DenAetherDuration.resolved(engine: self.engine.duration,
                                                          item: self.engine.currentAVPlayer?.currentItem?.duration)
                self.continuation?.yield(DenPlaybackProgress(time: time, duration: duration))
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// A display label for a track: prefer the container/HLS name (so neutral tracks such as
    /// `"Unknown (in file)"` or `"English · OpenSubtitles"` keep their identity), falling back to language or codec.
    private static func label(_ track: TrackInfo) -> String {
        !track.name.isEmpty ? track.name : (track.language ?? track.codec)
    }
}
