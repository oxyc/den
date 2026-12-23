import AetherEngine
import Testing
@testable import Den

@Suite("AetherEngine load options")
struct AetherLoadOptionsTests {
    @Test("loads serve loopback segments progressively unless the kill switch turns it off")
    func test_loadOptionsServeSegmentsProgressively() {
        let on = AetherBackend.loadOptions(headers: ["X-A": "1"], bridge: .surroundCompat,
                                           preferredAudioLanguages: ["fi"],
                                           preferredSubtitleLanguages: ["sv"],
                                           progressiveSegments: true)
        #expect(on.progressiveSegmentDelivery)
        #expect(on.httpHeaders == ["X-A": "1"])
        #expect(on.preferredAudioLanguages == ["fi"])
        #expect(on.nativeSubtitlePreferredLanguages == ["sv"],
                "a preferred third subtitle track must be moved to Aether's reliable native ordinal zero")
        #expect(on.forwardBufferSegments == 150)
        #expect(on.probesize == Int64(16 * 1_024 * 1_024))
        #expect(on.maxAnalyzeDuration == Int64(10 * 1_000_000))
        #expect(on.prepareNativeSubtitles,
                "eligible embedded text must be prepared before PiP/AirPlay takes the picture")

        let off = AetherBackend.loadOptions(headers: nil, bridge: .surroundCompat,
                                            preferredAudioLanguages: [], preferredSubtitleLanguages: [],
                                            progressiveSegments: false)
        #expect(!off.progressiveSegmentDelivery)
        #expect(off.httpHeaders.isEmpty)
    }
}
