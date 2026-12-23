import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("PlayerModel fallback (A4)")
struct PlayerModelTests {
    @Test("native UI is prepared before the backend stops, once")
    func test_prepareUIBeforeStop() async {
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [URL(string: "https://x/a.mkv")!], makeBackend: { _ in stub })
        await model.start()
        let stopsBeforeExit = stub.calls.filter { $0 == "stop" }.count
        var preparedBeforeBackend = false
        var preparations = 0
        model.prepareUIForStop = {
            preparations += 1
            preparedBeforeBackend = stub.calls.filter { $0 == "stop" }.count == stopsBeforeExit
        }

        model.stop()
        model.stop()

        #expect(preparedBeforeBackend)
        #expect(preparations == 1)
        #expect(stub.calls.filter { $0 == "stop" }.count == stopsBeforeExit + 1)
    }

    @Test("media that can't open falls back, never play()s dead media, and surfaces an error")
    func test_loadFailureNoPlay() async {
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false]
        let model = PlayerModel(candidates: [URL(string: "https://x/a.mkv")!], makeBackend: { _ in stub })
        await model.start()
        guard case .failed = model.state else { Issue.record("expected .failed, got \(model.state)"); return }
        #expect(!stub.calls.contains("play"))
        // The error message drives the recovery overlay ("Try another source" → Sources, UX-04).
        #expect(model.errorMessage != nil)
    }

    @Test("a failed first source advances to the next, which plays — on the reused backend")
    func test_fallbackToNextPlays() async {
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false, true]   // 1st open fails, 2nd succeeds
        let urls = [URL(string: "https://x/a.mkv")!, URL(string: "https://x/b.mkv")!]
        let model = PlayerModel(candidates: urls, makeBackend: { _ in stub })
        await model.start()
        #expect(stub.calls.contains("play"))           // the 2nd source played
        #expect(stub.loadedURLs == urls)               // tried both, in order
        #expect(model.backend === stub)                // same backend reused (no backend rebuild)
    }

    @Test("a source that fails to open is reported dead, so resume doesn't retry it first")
    func test_failedSourceMarkedDead() async {
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false, true]   // 1st open fails, 2nd succeeds
        let urls = [URL(string: "https://x/a.mkv")!, URL(string: "https://x/b.mkv")!]
        nonisolated(unsafe) var dead: [URL] = []
        let model = PlayerModel(candidates: urls, onDeadStream: { dead.append($0) },
                                makeBackend: { _ in stub })
        await model.start()
        #expect(dead == [urls[0]])          // only the failed first source is remembered dead
        #expect(stub.calls.contains("play"))
    }

    @Test("a rate-limited open condemns nothing and stops walking the list")
    func test_rateLimitedOpen_waits() async {
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false, true]
        stub.reportedFailure = PlaybackFailure(kind: "sourceRateLimited", code: 429)
        let urls = [URL(string: "https://x/a.mkv")!, URL(string: "https://x/b.mkv")!]
        nonisolated(unsafe) var dead: [URL] = []
        let model = PlayerModel(candidates: urls, onDeadStream: { dead.append($0) }, makeBackend: { _ in stub })
        await model.start()
        #expect(dead.isEmpty)
        #expect(stub.loadedURLs == [urls[0]], "every other source would be refused the same way")
        #expect(model.errorMessage != nil)
    }

    @Test("a device-side failure moves on without condemning the release")
    func test_deviceFailure_skipsWithoutCondemning() async {
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false, true]
        stub.reportedFailure = PlaybackFailure(kind: "audioBridgeProducedNoOutput")
        let urls = [URL(string: "https://x/a.mkv")!, URL(string: "https://x/b.mkv")!]
        nonisolated(unsafe) var dead: [URL] = []
        let model = PlayerModel(candidates: urls, onDeadStream: { dead.append($0) }, makeBackend: { _ in stub })
        await model.start()
        #expect(dead.isEmpty)
        #expect(stub.loadedURLs == urls)
    }

    @Test("proxyHeaders are sent to the backend's load")
    func test_player_sendsProxyHeaders() async {
        let stub = StubBackend(kind: .avPlayer)
        let url = URL(string: "https://cdn.example/a.mkv")!
        let headers = ["Authorization": "Bearer rd", "User-Agent": "den"]
        let model = PlayerModel(candidates: [url], headers: [url: headers], makeBackend: { _ in stub })
        await model.start()
        #expect(stub.loadedHeaders.first.flatMap { $0 } == headers)
    }

    @Test("a stopped player is released: nothing it started keeps it, or its backend, alive")
    func test_stoppedPlayerIsReleased() async throws {
        weak var released: PlayerModel?
        weak var releasedBackend: StubBackend?
        do {
            let stub = StubBackend(kind: .universal)
            let model = PlayerModel(candidates: [URL(string: "https://x/a.mkv")!], makeBackend: { _ in stub })
            await model.start()
            #expect(stub.calls.contains("play"))
            model.stop()
            model.stop()
            #expect(stub.calls.filter { $0 == "stop" }.count == 2, "one reset before the load, one teardown")
            released = model
            releasedBackend = stub
        }
        // The progress pump and its state watcher unwind on their own executor turn after the cancel.
        for _ in 0..<50 where released != nil || releasedBackend != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(released == nil)
        #expect(releasedBackend == nil)
    }
}

/// The layer the playback audit found untested: not the fallback RULES (those are DenKit-tested and were
/// individually correct), but the glue that decides what to feed them. Every false "Reconnecting…" this
/// week came from a signal read wrongly here, and none of it was covered.
@MainActor
@Suite("PlayerModel stall inputs")
struct PlayerModelStallInputTests {
    private func model(_ stub: StubBackend) async -> PlayerModel {
        let model = PlayerModel(candidates: [URL(string: "https://x/a.mkv")!], makeBackend: { _ in stub })
        await model.start()
        return model
    }

    private func telemetry(bitrate: Double?, throughput: Double?, software: Bool? = nil) -> PlaybackTelemetry {
        PlaybackTelemetry(engine: "stub", bitrateMbps: bitrate, throughputMbps: throughput,
                          softwareDecode: software)
    }

    @Test("an unmeasurable pipe is unknown, never 'dead'")
    func test_dataArriving_unknownIsNotDead() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        // No telemetry at all — the first seconds of every load, and after every reload.
        #expect(model.dataArriving == nil)
        // A snapshot that measured nothing. Reading this as zero is what put a slow first buffer on the
        // 8-second window instead of the 30-second one and spent the reload budget on it.
        model.lastTelemetry = telemetry(bitrate: nil, throughput: nil)
        #expect(model.dataArriving == nil)
    }

    @Test("the measured link rate answers; the demuxer's mean is trusted upward only")
    func test_dataArriving_prefersMeasuredRate() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        // With no measured link rate, a POSITIVE demuxer figure still proves bytes are arriving.
        model.lastTelemetry = telemetry(bitrate: 12.0, throughput: nil)
        #expect(model.dataArriving == true)
        // A ZERO from that field proves nothing: the reader fetches a large range then parks on
        // backpressure, so the engine's own notes record it reading 0.00 through a healthy session.
        model.lastTelemetry = telemetry(bitrate: 0, throughput: nil)
        #expect(model.dataArriving == nil)
        // The measured link rate wins when it has one: it is measured over the seconds bytes actually
        // arrived in, where the demuxer's figure is a wall-clock mean over the same window.
        model.lastTelemetry = telemetry(bitrate: 0, throughput: 8.0)
        #expect(model.dataArriving == true)
    }

    @Test("a reported rebuffer is delivery working, not a dry pipe")
    func test_delivery_rebufferingIsFetching() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedStall = .rebuffering
        let model = await model(stub)
        // No telemetry to infer from: the engine's own account has to carry it, or a healthy-but-slow
        // stream gets the tight window meant for a dead link.
        #expect(model.deliveryAssessment(.rebuffering).fetching)
        #expect(model.deliveryAssessment(.reconnecting).fetching == false)
    }

    @Test("decode starvation needs evidence the bytes are flowing, not an absence of evidence")
    func test_delivery_decodeStarvationNeedsPositiveEvidence() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        // Software path, but nothing measurable: blaming the decoder here would skip the reload rungs and
        // switch source on a stream nobody has measured.
        model.lastTelemetry = telemetry(bitrate: nil, throughput: nil, software: true)
        #expect(model.deliveryAssessment(nil).decodeStarved == false)
        // A rebuffer is NOT that evidence: the engine defines it as bytes arriving too slowly, so
        // blaming the decoder there tells a viewer whose network dipped that their release can't decode.
        #expect(model.deliveryAssessment(.rebuffering).decodeStarved == false)
        // And it must stay false when the rate IS measurable — which during a throttled rebuffer it is,
        // steadily and positively. A first attempt at this fix only handled the unmeasurable case and so
        // changed nothing for the scenario it was written for.
        model.lastTelemetry = telemetry(bitrate: 2.1, throughput: 2.1, software: true)
        #expect(model.deliveryAssessment(.rebuffering).decodeStarved == false)
        #expect(model.deliveryAssessment(.reconnecting).decodeStarved == false)
        // The engine reporting normal playback while the playhead sits still IS.
        #expect(model.deliveryAssessment(PlaybackStall.none).decodeStarved)
        // And a hardware-decoded stream is never decode-starved, however it's delivering.
        model.lastTelemetry = telemetry(bitrate: 12.0, throughput: 12.0, software: false)
        #expect(model.deliveryAssessment(.rebuffering).decodeStarved == false)
    }

    @Test("a rendered frame confirms playback; its absence doesn't confirm on its own")
    func test_confirmation_usesRenderedFrame() async {
        // Not confirmed while the engine says no picture has reached the screen — that whole window
        // belongs to the patient pre-confirm watchdog, not the mid-playback ladder.
        let waiting = StubBackend(kind: .universal)
        waiting.reportedState = .playing
        waiting.reportedFirstFrame = false
        let notYet = PlayerModel(candidates: [URL(string: "https://x/a.mkv")!], makeBackend: { _ in waiting })
        // Only the rendered frame is under test: the 10 s backstop would confirm whenever a busy main actor
        // reached this check that late, through the model's own watchdog as much as through this call.
        notYet.confirmBackstop = .infinity
        await notYet.start()
        await notYet.refreshState(generation: notYet.generation)
        #expect(notYet.videoConfirmed == false)
        #expect(notYet.firstFrameTiming != nil)
        #expect(notYet.telemetryLogger.session.playedAFrame == false)

        // A frame on screen confirms it immediately, with no playhead movement needed.
        let rendering = StubBackend(kind: .universal)
        rendering.reportedState = .playing
        rendering.reportedFirstFrame = true
        let confirmed = await model(rendering)
        await confirmed.refreshState(generation: confirmed.generation)
        #expect(confirmed.videoConfirmed)
        #expect(confirmed.firstFrameTiming == nil)
        #expect(confirmed.telemetryLogger.session.playedAFrame)
        notYet.stop()
        confirmed.stop()
    }

    @Test("a moving playhead confirms compatibility playback without inventing a painted frame")
    func test_confirmation_playheadEvidenceDoesNotEndFirstFrameMetric() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = false
        let model = await model(stub)
        model.confirmBackstop = .infinity
        model.firstTickTime = 120
        model.progress = PlaybackProgress(time: 121, duration: 2_500)

        await model.refreshState(generation: model.generation)

        #expect(model.videoConfirmed)
        #expect(model.firstFrameTiming != nil)
        #expect(!model.telemetryLogger.session.playedAFrame)

        stub.reportedFirstFrame = true
        await model.refreshState(generation: model.generation)

        #expect(model.firstFrameTiming == nil, "later renderer evidence closes the metric exactly then")
        #expect(model.telemetryLogger.session.playedAFrame)
        model.stop()
    }

    @Test("the compatibility backstop confirms recovery without inventing a first frame")
    func test_confirmation_backstopDoesNotEndFirstFrameMetric() async throws {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = false
        let model = await model(stub)
        model.confirmBackstop = 0

        await model.refreshState(generation: model.generation)

        #expect(model.videoConfirmed, "the compatibility backstop still uncovers playback and arms recovery")
        #expect(model.firstFrameTiming != nil, "elapsed time is not a measured first frame")
        #expect(model.telemetryLogger.session.playedAFrame == false)

        let ended = try #require(model.reportPerformance(nil))
        #expect(ended.outcome == .abandoned,
                "a backstop-only session remains truthfully abandoned when its end metric is emitted")
        model.stop()
    }

    @Test("real evidence arriving after the backstop closes the first-frame metric once")
    func test_confirmation_realEvidenceAfterBackstopEndsMetric() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = false
        let model = await model(stub)
        model.confirmBackstop = 0
        await model.refreshState(generation: model.generation)
        #expect(model.firstFrameTiming != nil)

        stub.reportedFirstFrame = true
        await model.refreshState(generation: model.generation)

        #expect(model.firstFrameTiming == nil)
        #expect(model.telemetryLogger.session.playedAFrame)
        model.stop()
    }

    /// Device log, 2026-10-30: a 4K Dolby Vision release took 19.5 s to open and 6.3 s to switch the display, so
    /// the engine began playing 27 s after the load. Measured from the load, the 25 s no-frame deadline had already
    /// passed, and the source was condemned 0.55 s into playback while AVPlayer was still mounting its fallback
    /// playlist.
    @Test("the no-frame deadline counts from when playback began, not from the load")
    func test_noFrameDeadline_startsWhenPlaying() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = false
        let model = await model(stub)
        model.loadStartedAt = Date().addingTimeInterval(-30)
        await model.refreshState(generation: model.generation)
        #expect(model.videoConfirmed, "the backstop confirms a stream that reports nothing else")
        #expect(model.neverRenderedHandled == false, "half a second into playback is not a missing picture")

        model.playingSince = Date().addingTimeInterval(-(PlaybackSession.noFrameDeadline + 1))
        await model.refreshState(generation: model.generation)
        #expect(model.neverRenderedHandled, "past the deadline since playback began, it is judged")
    }

    /// Device log, 2026-10-17: AVPlayer refused an H.264 remux and the engine rebuilt the session on its software
    /// decoder. Den had already confirmed the source, so nothing covered AVKit, which showed its red failure glyph
    /// over the refused item for the whole switch — reading as a broken source when it was about to play.
    @Test("a decoder switch after the first frame puts Den's own status over the player until the new path shows")
    func test_decoderSwitchCoversThePlayer() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        stub.reportedFirstFrame = true
        let model = await model(stub)
        await model.refreshState(generation: model.generation)
        #expect(model.videoConfirmed)
        #expect(PlayerView.cover(model) == nil, "a confirmed picture is not covered")

        stub.reportedSwitchingDecoder = true
        await model.refreshState(generation: model.generation)
        #expect(PlayerView.cover(model) == .switchingDecoder)

        stub.reportedSwitchingDecoder = false
        await model.refreshState(generation: model.generation)
        #expect(PlayerView.cover(model) == nil, "the cover comes down with the new path's first frame")

        // A failure has its own screen; the switch cover never sits on top of it.
        stub.reportedSwitchingDecoder = true
        await model.refreshState(generation: model.generation)
        model.errorMessage = "Couldn’t play"
        #expect(PlayerView.cover(model) == nil)
    }

    @Test("the stuck-source prompt only ever covers a source that never started")
    func test_readAheadNotice_onlyBeforeASourceStarts() async {
        // A source that never got going, frozen well past the notice delay: this is what the prompt is for.
        let stuck = StubBackend(kind: .universal)
        let never = await model(stuck)
        never.loadStartedAt = Date().addingTimeInterval(-60)
        never.playheadMovedAt = Date().addingTimeInterval(-30)
        #expect(never.isReadingAheadToResume)

        // The same freeze after the source has actually played is a mid-playback stall, which the ladder
        // handles. Raising "this source isn't starting" over a stream that ran for twenty minutes — which
        // a pause does, since a pause freezes the playhead — sends the viewer hunting for another source.
        never.sourceEverPlayed = true
        #expect(never.isReadingAheadToResume == false)
    }

    @Test("a pause is not time spent frozen")
    func test_pauseDoesNotAccumulateAsAFrozenPlayhead() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .paused
        let model = await model(stub)
        model.loadStartedAt = Date().addingTimeInterval(-60)
        model.playheadMovedAt = Date().addingTimeInterval(-300)   // a five-minute pause
        await model.refreshState(generation: model.generation)
        // Anchored to now, so resuming doesn't hand the watchdogs the whole pause as a freeze.
        #expect(Date().timeIntervalSince(model.playheadMovedAt) < 1)
        #expect(model.isReadingAheadToResume == false)
    }

    @Test("playing past the start threshold latches a source as started")
    func test_sourceEverPlayed_latchesOncePlayheadAdvances() async {
        let stub = StubBackend(kind: .universal)
        stub.reportedState = .playing
        let model = await model(stub)
        model.progress = PlaybackProgress(time: 5, duration: 2500)
        await model.refreshState(generation: model.generation)
        #expect(model.sourceEverPlayed == false)   // five seconds in is not "started"
        model.progress = PlaybackProgress(time: 45, duration: 2500)
        await model.refreshState(generation: model.generation)
        #expect(model.sourceEverPlayed)
        // Latched: scrubbing back towards the beginning must not re-arm the prompt.
        model.progress = PlaybackProgress(time: 2, duration: 2500)
        await model.refreshState(generation: model.generation)
        #expect(model.sourceEverPlayed)
    }

    @Test("currentStreamIdentity uses Hearth sourceOptionID so memories match resolved sources")
    func test_currentStreamIdentity_usesHearthSourceOptionID() throws {
        let url = URL(string: "https://hearth.invalid/option/opt-77")!
        let source = try #require(HearthPlaybackSource(
            baseURL: URL(string: "https://hearth.example")!,
            contentRef: "movie:9", sourceOptionID: "opt-77"
        ))
        let model = PlayerModel(
            candidates: [url],
            streamFilenames: [url: "Movie.2025.1080p.mkv"],
            hearthPlaybackSources: [url: source],
            makeBackend: { _ in StubBackend(kind: .universal) }
        )
        #expect(model.currentStreamIdentity == "opt:opt-77")
    }
}
