@testable import DenKit
import Testing

@Suite("Subtitle track visibility")
struct SubtitleTrackVisibilityPolicyTests {
    @Test("allow lists retain unknown tracks and reject known unselected languages")
    func allowList() {
        #expect(SubtitleTrackVisibilityPolicy.allows(language: nil, shownLanguages: ["en"]))
        #expect(SubtitleTrackVisibilityPolicy.allows(language: "und", shownLanguages: ["en"]))
        #expect(SubtitleTrackVisibilityPolicy.allows(language: "eng", shownLanguages: ["en"]))
        #expect(!SubtitleTrackVisibilityPolicy.allows(language: "spa", shownLanguages: ["en"]))
    }

    @Test("limits are stable within one inventory")
    func perInventoryLimit() {
        let indices = SubtitleTrackVisibilityPolicy.visibleIndices(
            languages: ["eng", "en-US", "spa"], shownLanguages: ["en", "es"], maximumPerLanguage: 1
        )
        #expect(indices == [0, 2])
    }
}
