import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Subtitle preference persistence")
struct SubtitlePreferenceTests {
    private func defaults() -> UserDefaults {
        let suite = "subtitle-preference-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("fresh, explicit Off, and automatic are distinct")
    func test_explicitOff() {
        let storage = defaults()
        let fresh = UserPreferences(defaults: storage)
        #expect(!fresh.hasExplicitSubtitlePreference)
        #expect(fresh.preferredSubtitleLanguage == nil)

        fresh.setPreferredSubtitleLanguage(nil)
        let off = UserPreferences(defaults: storage)
        #expect(off.hasExplicitSubtitlePreference)
        #expect(off.preferredSubtitleLanguage == nil)

        off.resetPreferredSubtitleLanguage()
        #expect(!UserPreferences(defaults: storage).hasExplicitSubtitlePreference)
    }

    @Test("an older stored language migrates as an explicit choice")
    func test_legacyLanguage() {
        let storage = defaults()
        storage.set("sv", forKey: "den.preferredSubtitleLanguage")
        let preferences = UserPreferences(defaults: storage)
        #expect(preferences.hasExplicitSubtitlePreference)
        #expect(preferences.preferredSubtitleLanguage == "sv")
    }
}
