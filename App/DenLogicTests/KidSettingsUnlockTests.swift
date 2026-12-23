import DenKit
import Foundation
import Testing
@testable import Den

/// A Kid's Settings are the full ones, so they open only with the Owner PIN, for one viewing session.
@MainActor
@Suite("Kid Settings unlock")
struct KidSettingsUnlockTests {
    private func controls() -> ParentalControls {
        ParentalControls(secure: InMemorySecureStore(),
                         defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
    }

    @Test("open only with the Owner PIN, and relock with the next profile change")
    func unlockAndRelock() {
        let controls = controls()
        #expect(controls.unlockSettings(pin: "anything"), "with no PIN set there is nothing to ask")
        #expect(!controls.settingsUnlocked, "and nothing was unlocked")
        controls.setPIN("1234")
        #expect(!controls.unlockSettings(pin: "0000"))
        #expect(!controls.settingsUnlocked)
        #expect(controls.unlockSettings(pin: "1234"))
        #expect(controls.settingsUnlocked)
        controls.relockSettings()
        #expect(!controls.settingsUnlocked, "a profile change ends the unlock")
    }
}
