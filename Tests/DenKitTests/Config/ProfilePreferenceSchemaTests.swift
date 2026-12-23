@testable import DenKit
import Testing

@Suite("Profile preference schema")
struct ProfilePreferenceSchemaTests {
    @Test("profile keys are unique and exclude household maturity migration state")
    func scope() {
        #expect(ProfilePreferenceSchema.keys.count == ProfilePreferenceSchema.keySet.count)
        #expect(!ProfilePreferenceSchema.keySet.contains("den.maturityCeiling"))
        #expect(ProfilePreferenceSchema.keySet.contains("den.hasExplicitSubtitlePreference"))
    }

    @Test("profile values use one strict cross-client validator")
    func values() {
        #expect(ProfilePreferenceSchema.accepts(.int(3), for: "den.maxSubtitlesPerLanguage"))
        #expect(!ProfilePreferenceSchema.accepts(.int(101), for: "den.maxSubtitlesPerLanguage"))
        #expect(ProfilePreferenceSchema.accepts(.string("en"), for: "den.preferredAudioLanguage"))
        #expect(!ProfilePreferenceSchema.accepts(.string("EN"), for: "den.preferredAudioLanguage"))
        #expect(!ProfilePreferenceSchema.accepts(.string("remember"), for: "den.playbackSourcePolicy"))
        #expect(!ProfilePreferenceSchema.accepts(.string("torbox"), for: "den.preferredPlaybackSource"))
        #expect(ProfilePreferenceSchema.accepts(.string("US"), for: "den.watchRegion"))
        #expect(!ProfilePreferenceSchema.accepts(.string("us"), for: "den.watchRegion"))
        #expect(!ProfilePreferenceSchema.accepts(.bool(true), for: "den.unknown"))
    }
}
