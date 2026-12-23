import Testing
import Foundation
@testable import DenKit

@Suite("Binge plan (VX-08)")
struct BingePlanTests {
    private func stream(id: String, binge: String? = nil, res: Resolution = .unknown) -> RankedStream {
        var meta = StreamMetadata(); meta.resolution = res
        let hints = BehaviorHints(bingeGroup: binge, notWebReady: false, proxyHeaders: nil,
                                  countryAllowlist: nil, videoHash: nil, videoSize: nil)
        let s = AddonStream(id: id, url: URL(string: "https://x/\(id)")!, title: id, behaviorHints: hints)
        return RankedStream(stream: s, metadata: meta)
    }

    @Test("prefetch fires at/after the halfway mark, not before (AC1)")
    func test_shouldPrefetch() {
        #expect(BingePlan.shouldPrefetch(time: 50, duration: 100))           // boundary 0.5
        #expect(BingePlan.shouldPrefetch(time: 80, duration: 100))
        #expect(BingePlan.shouldPrefetch(time: 49, duration: 100) == false)
        #expect(BingePlan.shouldPrefetch(time: 100, duration: 0) == false)   // unknown duration
        #expect(BingePlan.shouldPrefetch(time: 30, duration: 100, threshold: 0.25))  // custom
    }

    @Test("continuity: same bingeGroup wins (AC2)")
    func test_locksBingeGroup() {
        let candidates = [stream(id: "a", binge: "other"), stream(id: "b", binge: "PACK-1"),
                          stream(id: "c", binge: "PACK-1")]
        let pick = BingePlan.continuationSource(from: candidates, bingeGroup: "PACK-1", preferredResolution: nil)
        #expect(pick?.id == "b")   // first matching the group
    }

    @Test("continuity: a padded bingeGroup is still the same family")
    func test_bingeGroupIgnoresPadding() {
        let candidates = [stream(id: "a", binge: "other"), stream(id: "b", binge: " PACK-1 ")]
        #expect(BingePlan.continuationSource(from: candidates, bingeGroup: "PACK-1", preferredResolution: nil)?.id == "b")
        #expect(BingePlan.continuationSource(from: candidates, bingeGroup: " PACK-1\n", preferredResolution: nil)?.id == "b")
    }

    @Test("continuity: remembered quality when no bingeGroup match (AC3)")
    func test_qualityMemory() {
        let candidates = [stream(id: "4k", res: .uhd4k), stream(id: "1080", res: .fullHD1080)]
        let pick = BingePlan.continuationSource(from: candidates, bingeGroup: nil, preferredResolution: .fullHD1080)
        #expect(pick?.id == "1080")   // matches the series' remembered resolution, not the top-ranked 4K
    }

    @Test("continuity: falls back to the ranker's top pick")
    func test_fallbackTopRanked() {
        let candidates = [stream(id: "top"), stream(id: "next")]
        #expect(BingePlan.continuationSource(from: candidates, bingeGroup: "absent",
                                             preferredResolution: .uhd4k)?.id == "top")
        #expect(BingePlan.continuationSource(from: [], bingeGroup: nil, preferredResolution: nil) == nil)
    }

    @Test("fatigue: auto-advance stops after the consecutive limit (AC4)")
    func test_fatigueGuard() {
        #expect(BingePlan.shouldAutoAdvance(consecutiveAutoAdvances: 0))
        #expect(BingePlan.shouldAutoAdvance(consecutiveAutoAdvances: 1))
        #expect(BingePlan.shouldAutoAdvance(consecutiveAutoAdvances: 2) == false)  // the 3rd unattended start asks
        #expect(BingePlan.shouldAutoAdvance(consecutiveAutoAdvances: 1, limit: 1) == false)
    }
}
