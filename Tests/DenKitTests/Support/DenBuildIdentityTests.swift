import Foundation
import Testing
@testable import DenKit

@Suite("Keychain services follow the configured bundle identifier")
struct DenBuildIdentityTests {
    /// Keychain items written by every earlier build live under these exact names. A different value would leave the
    /// household key, the profile keys and every credential behind on the next install.
    @Test("fi.oxy.den keeps the Keychain services it has always used")
    func existingIdentityKeepsItsServices() {
        #expect(DenBuildIdentity.tvKeychainService(bundleIdentifier: "fi.oxy.den") == "fi.oxy.den")
        #expect(DenBuildIdentity.mobileKeychainService(bundleIdentifier: "fi.oxy.den") == "fi.oxy.den.mobile")
    }

    @Test("another identity gets its own services")
    func otherIdentity() {
        #expect(DenBuildIdentity.tvKeychainService(bundleIdentifier: "com.example.den") == "com.example.den")
        #expect(DenBuildIdentity.mobileKeychainService(bundleIdentifier: "com.example.den") == "com.example.den.mobile")
    }

    @Test("the Info.plist identity wins over an extension's own bundle identifier")
    func infoKeyWins() {
        let info: [String: Any] = [DenBuildIdentity.infoKey: "fi.oxy.den"]
        #expect(DenBuildIdentity.bundleIdentifier(info: info, fallback: "fi.oxy.den.topshelf") == "fi.oxy.den")
        #expect(DenBuildIdentity.bundleIdentifier(info: [:], fallback: "fi.oxy.den") == "fi.oxy.den")
        #expect(DenBuildIdentity.bundleIdentifier(info: [DenBuildIdentity.infoKey: ""], fallback: nil)
                == "com.example.den")
    }
}
