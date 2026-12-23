import Foundation
import Testing
@testable import Den

@Suite("Owner PIN management handoff")
struct OwnerPINManagementHandoffTests {
    @Test("the public Web handoffs are exact routes with no household or credential material", arguments: [
        (OwnerPINManagementHandoff.section, "content"),
        (GuestManagementHandoff.section, "sharing"),
        (HouseholdCredentialManagementHandoff.metadataSection, "connections"),
        (HouseholdCredentialManagementHandoff.appleTVAccessSection, "advanced"),
        (TrackerManagementHandoff.section, "connections"),
    ])
    func publicRoute(section: String, fragment: String) throws {
        let url = try #require(DenWeb.settings(section, origin: URL(string: "https://d.den.example")))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "https")
        #expect(components.host == "d.den.example")
        #expect(components.path == "/settings")
        #expect(components.fragment == fragment)
        #expect(components.query == nil)
        #expect(components.user == nil)
        #expect(components.password == nil)
    }
}
