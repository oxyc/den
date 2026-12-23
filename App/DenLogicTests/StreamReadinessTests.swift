import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Stream readiness")
struct StreamReadinessTests {
    private func stream(_ id: String, resolution: Resolution,
                        control: SourceControl? = nil) -> RankedStream {
        var meta = StreamMetadata()
        meta.resolution = resolution
        return RankedStream(stream: AddonStream(id: id, url: URL(string: "https://x/\(id)")!,
                                                title: id, behaviorHints: .none,
                                                sourceControl: control),
                            metadata: meta)
    }

    @Test("the quality badge follows server order and prefers actionable sources")
    func test_qualityBadgeFollowsServerOrder() {
        let unactionable = stream(
            "a", resolution: .uhd4k,
            control: SourceControl(sourceOptionID: "opt-a", readiness: .unavailable, actions: [])
        )
        let playable = stream(
            "b", resolution: .fullHD1080,
            control: SourceControl(sourceOptionID: "opt-b", readiness: .ready, actions: [.play])
        )
        #expect(QualityBadge.best([unactionable, playable])?.resolution == .fullHD1080)

        let direct = [stream("c", resolution: .uhd4k), stream("d", resolution: .hd720)]
        #expect(QualityBadge.best(direct)?.resolution == .uhd4k)
    }

    @Test("an automatic fallback skips sources marked not ready")
    func test_fallbackSkipsNotReady() {
        let ready = [true, false, true, false]
        #expect(PlaybackFallback.nextReadyIndex(after: 0, isReady: { ready[$0] }, count: 4) == 2)
        #expect(PlaybackFallback.nextReadyIndex(after: 2, isReady: { ready[$0] }, count: 4) == nil)
    }
}
