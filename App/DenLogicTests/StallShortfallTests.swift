import DenKit
import Foundation
import Testing
@testable import Den

/// A stream waiting for data says so, and why when the numbers do: seconds ready, and the ORIGIN's rate against
/// what the release needs. Seen on 2026-10-30 with a 1080p release arriving at 2.8 Mbps for a 6.9 Mbps file.
@MainActor
@Suite("The buffer notice shows what is ready and a download too slow for the release")
struct StallShortfallTests {
    private let url = URL(string: "https://x/a.mkv")!

    /// A 49-minute episode of 2.5 GB: about 6.8 Mbps, with the origin delivering 2.8 Mbps over the last 6 s.
    private func waitingModel(originMbps: Double = 2.8) -> PlayerModel {
        let model = PlayerModel(candidates: [url], sizes: [url: 2_500_000_000])
        model.progress = PlaybackProgress(time: 600, duration: 2940)
        model.videoConfirmed = true
        model.state = .playing
        model.playheadMovedAt = Date().addingTimeInterval(-10)
        let now = ProcessInfo.processInfo.systemUptime
        model.playbackSession.sample(originBytes: 0, bufferSeconds: nil, at: now - 6)
        model.playbackSession.sample(originBytes: Int64(originMbps * 6 * 125_000), bufferSeconds: nil, at: now)
        return model
    }

    private func telemetry(buffer: Double, loopback: Double? = 1_900) -> PlaybackTelemetry {
        PlaybackTelemetry(engine: "test", bitrateMbps: 6.9, throughputMbps: loopback, bufferSeconds: buffer)
    }

    @Test("waiting on a slow origin, both the seconds ready and both rates show")
    func test_waitingShowsReadyAndRates() {
        let model = waitingModel()
        model.updateBufferStatus(telemetry(buffer: 3.7))
        #expect(model.bufferStatus?.readySeconds == 3)
        #expect(model.bufferStatus?.shortfall == .init(arrivingMbps: 3, neededMbps: 7),
                "the loopback's 1900 Mbps is never shown as a download rate")
        #expect(model.bufferStatus?.playsThroughInMinutes != nil, "short, so when the rest plays through is said")
    }

    @Test("playing smoothly, nothing shows")
    func test_playingShowsNothing() {
        let model = waitingModel()
        model.playheadMovedAt = Date()
        model.updateBufferStatus(telemetry(buffer: 20))
        #expect(model.bufferStatus == nil, "a moving picture whose startup kept up says nothing")
    }

    @Test("a fast enough origin shows only what is ready")
    func test_fastEnoughShowsOnlyReady() {
        let model = waitingModel(originMbps: 40)
        model.updateBufferStatus(telemetry(buffer: 0.2))
        #expect(model.bufferStatus == .init(readySeconds: 0, shortfall: nil))
    }

    @Test("paused on a slow origin: no waiting and no rate, but what is ready and when it plays through")
    func test_pausedShowsTheLead() {
        let model = waitingModel()
        model.state = .paused
        model.updateBufferStatus(telemetry(buffer: 30))
        #expect(model.bufferStatus?.readySeconds == 30)
        #expect(model.bufferStatus?.shortfall == nil, "paused, nothing is waiting for data")
        #expect(model.bufferStatus?.playsThroughInMinutes != nil)
    }
}
