@testable import Den
import DenLibraryClient
import Testing

@Suite("Mobile profile accessibility authority")
struct MobileProfileIDTests {
    @Test("persistent profiles retain their authenticated directory identifiers")
    func persistentAuthority() {
        #expect(MobileProfileAccessibilityIdentifier.authority(role: .owner, rawID: "owner-id") == "owner-id")
        #expect(MobileProfileAccessibilityIdentifier.authority(role: .kid, rawID: "kid-id") == "kid-id")
        #expect(MobileProfileAccessibilityIdentifier.card(role: .owner, rawID: "owner-id") == "profile_card_owner-id")
        #expect(
            MobileProfileAccessibilityIdentifier.settingsActive(role: .kid, rawID: "kid-id")
                == "settings_active_profile_kid-id"
        )
    }

    @Test("ephemeral visitors use the stable visitor authority")
    func visitorAuthority() {
        #expect(MobileProfileAccessibilityIdentifier.authority(role: .visitor, rawID: "random-visit") == "visitor")
        #expect(MobileProfileAccessibilityIdentifier.card(role: .visitor, rawID: "random-visit") == "profile_card_visitor")
        #expect(
            MobileProfileAccessibilityIdentifier.settingsActive(role: .visitor, rawID: "random-visit")
                == "settings_active_profile_visitor"
        )
    }
}
