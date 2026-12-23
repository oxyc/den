import DenKit
import Foundation
import Testing
@testable import Den

/// What the stuck prompt is allowed to claim. It told a viewer "it hasn't sent any video yet" about a
/// source that had played ten seconds and then run dry — which sends them to wait for something that
/// already happened, instead of switching to a release the link can actually carry.
@MainActor
@Suite("Stalled-source copy")
struct StalledCopyTests {
    private func model(sizeBytes: Int? = nil) async -> PlayerModel {
        let url = URL(string: "https://x/a.mkv")!
        let stub = StubBackend(kind: .universal)
        let model = PlayerModel(candidates: [url], sizes: sizeBytes.map { [url: $0] } ?? [:],
                                makeBackend: { _ in stub })
        await model.start()
        return model
    }

    @Test("a source that played and stopped is not one that never started")
    func test_stalledAfterPlaying() async {
        let model = await model()
        #expect(!model.stalledAfterPlaying, "nothing has played yet")
        model.progress = PlaybackProgress(time: 10, duration: 2933)
        #expect(model.stalledAfterPlaying, "ten seconds of picture is not 'no video yet'")
        // A hair of movement is not playback — the engine reports fractions before the first frame.
        model.progress = PlaybackProgress(time: 0.5, duration: 2933)
        #expect(!model.stalledAfterPlaying)
    }

    /// The number that makes the choice obvious: a 3266 MiB, 49-minute episode needs ~9.3 Mbps, and the
    /// link that stalled was giving 1.3 — seven times short, so no amount of waiting would have played it.
    /// (MiB, not Mb: the same slip put "about 9" in an earlier note and 8.9 in this test.)
    @Test("the required rate is the release's own size over its runtime")
    func test_requiredMbps() async {
        let model = await model(sizeBytes: 3266 * 1_048_576)
        model.progress = PlaybackProgress(time: 10, duration: 2933)
        let needed = model.requiredMbps
        #expect(abs((needed ?? 0) - 9.34) < 0.05)
    }

    @Test("an unknown size or duration states no rate rather than a wrong one")
    func test_requiredMbpsUnknown() async {
        let noSize = await model()
        noSize.progress = PlaybackProgress(time: 10, duration: 2933)
        #expect(noSize.requiredMbps == nil)

        let noDuration = await model(sizeBytes: 1_000_000)
        #expect(noDuration.requiredMbps == nil, "duration is still 0")
    }

    /// The bug the copy shipped with: "Arriving at 17.8 Mbps; this release needs about 7." — no unit on
    /// the second number, and an argument against its own headline. Enough arriving means the link is not
    /// why it stopped.
    /// The arriving figure is the origin's (`PlaybackSession.arrivingMbps`), fed here as six seconds of origin bytes.
    private func origin(_ model: PlayerModel, mbps: Double) {
        model.playbackSession.move(to: model.index)
        model.playbackSession.sample(originBytes: 0, bufferSeconds: nil, at: 0)
        model.playbackSession.sample(originBytes: Int64(mbps * 6 * 125_000), bufferSeconds: nil, at: 6)
    }

    @Test("the rate line matches what the numbers say")
    func test_rateLine() async {
        let model = await model(sizeBytes: 2_300_000_000)   // ~7 Mbps over 2645s
        model.progress = PlaybackProgress(time: 10, duration: 2645)

        origin(model, mbps: 1.3)
        let short = PlayerView.rateLine(model)
        #expect(short?.contains("can’t keep up") == true)

        origin(model, mbps: 17.8)
        let plenty = PlayerView.rateLine(model)
        #expect(plenty?.contains("arriving fine") == true, "17.8 against 7 is not a shortage")
        #expect(plenty?.contains("release itself") == true, "so it must point somewhere else")

        // Both figures carry a unit in either branch — the shipped bug was "needs about 7." full stop.
        for line in [short, plenty].compactMap({ $0 }) {
            #expect(line.components(separatedBy: "Mbps").count >= 3, "both numbers need units: \(line)")
        }
    }

    @Test("no rate line at all when either figure is missing")
    func test_rateLineNeedsBothFigures() async {
        let noSize = await model()
        noSize.progress = PlaybackProgress(time: 10, duration: 2645)
        origin(noSize, mbps: 5)
        #expect(PlayerView.rateLine(noSize) == nil)

        let noRate = await model(sizeBytes: 2_300_000_000)
        noRate.progress = PlaybackProgress(time: 10, duration: 2645)
        #expect(PlayerView.rateLine(noRate) == nil, "no telemetry yet")
    }
}
