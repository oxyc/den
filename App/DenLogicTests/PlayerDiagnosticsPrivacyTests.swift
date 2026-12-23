import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Player diagnostics privacy")
struct PlayerDiagnosticsPrivacyTests {
    @Test("lifecycle, recovery, watchdog and telemetry omit exact media positions from every sink")
    func productionPathsOmitPositions() async throws {
        let osEquivalent = RingBufferSink(capacity: 100)
        let diagnosticsRing = RingBufferSink(capacity: 100)
        let remoteEquivalent = RingBufferSink(capacity: 100)
        let log = DenLog(sinks: [osEquivalent, diagnosticsRing, remoteEquivalent], minLevel: .debug)
        let stub = StubBackend(kind: .universal)
        let url = try #require(URL(string: "https://example.test/source.mkv"))
        let model = PlayerModel(candidates: [url], startAt: 345_678, log: log, makeBackend: { _ in stub })
        await model.start()
        log.flush()
        for sink in [osEquivalent, diagnosticsRing, remoteEquivalent] { sink.clear() }

        await exerciseLifecycle(model, stub: stub)

        model.loadStartedAt = Date().addingTimeInterval(-60)
        model.playheadMovedAt = Date().addingTimeInterval(-30)
        model.state = .loading
        model.updateReadAheadNotice()
        await model.playFromStart()

        model.progress = PlaybackProgress(time: 456_789, duration: 567_890)
        _ = model.clampedResume(678_901)
        model.reactToHealth(PlaybackTelemetry(engine: "stub", bitrateMbps: 8, throughputMbps: 8))

        model.videoConfirmed = true
        model.state = .playing
        model.playingSince = Date().addingTimeInterval(-PlaybackSession.noFrameDeadline - 1)
        stub.reportedFirstFrame = false
        model.checkNeverRendered()

        stub.reportedState = .ended
        await model.refreshState(generation: model.generation)
        model.autoSkip = true
        model.skipSegments = SkipSegments([.intro: SkipSegment(kind: .intro, start: 0, end: 789_012)])
        model.progress = PlaybackProgress(time: 700_123, duration: 901_234)
        model.refreshActiveSkip()
        // A skip the player undid: the retry logs its attempt, never the segment's times.
        let start = ContinuousClock.now
        model.maybeAutoSkip(now: start)
        model.maybeAutoSkip(now: start.advanced(by: AutoSkipPolicy.countdown))
        model.progress = PlaybackProgress(time: 700_123, duration: 901_234)
        model.maybeAutoSkip(now: start.advanced(by: AutoSkipPolicy.countdown + .seconds(3)))

        model.telemetryLogger.begin(label: "bounded source", engine: "stub")
        model.telemetryLogger.sample(PlaybackTelemetry(engine: "stub", bitrateMbps: 8,
                                                       throughputMbps: 1, bufferSeconds: 0.1))
        model.telemetryLogger.end()
        model.stop()
        log.flush()

        let forbidden = [
            "123456", "234567", "345678", "456789", "567890", "678901", "700123", "789012", "901234",
        ]
        for sink in [osEquivalent, diagnosticsRing, remoteEquivalent] {
            expectSafe(sink.snapshot().map(\.message).joined(separator: "\n"), forbidden: forbidden)
        }
        let report = DiagnosticsBundle.build(appVersion: "1", denKitVersion: "1", engine: "stub",
                                             events: diagnosticsRing.snapshot())
        expectSafe(report, forbidden: forbidden)
    }

    private func exerciseLifecycle(_ model: PlayerModel, stub: StubBackend) async {
        model.progress = PlaybackProgress(time: 123_456, duration: 234_567)
        stub.reportedState = .playing
        model.pauseForBackground(background: true)
        await model.returnedToForeground()
        stub.reopenOutcome = .failed
        model.pauseForBackground(background: true)
        await model.returnedToForeground()
    }

    private func expectSafe(_ output: String, forbidden: [String]) {
        #expect(output.contains("scene: background"))
        #expect(output.contains("reopening while paused"))
        #expect(output.contains("outcome=reopened"))
        #expect(output.contains("outcome=failed"))
        #expect(output.contains("stuck-source prompt shown"))
        #expect(output.contains("starting source 0 from the beginning"))
        #expect(output.contains("resume point is past the end"))
        #expect(output.contains("duration resolved"))
        #expect(output.contains("never rendered a frame"))
        #expect(output.contains("end check:"))
        #expect(output.contains("outcome=seek_undone"))
        #expect(output.contains("buffer underrun"))
        for value in forbidden { #expect(!output.contains(value)) }
    }
}
