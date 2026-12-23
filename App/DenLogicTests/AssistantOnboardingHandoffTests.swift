import DenKit
import Foundation
import Testing
@testable import Den

@Suite("Assistant onboarding handoff")
struct AssistantOnboardingHandoffTests {
    static let origin = URL(string: "https://d.den.example")!

    @Test("the public Web handoff carries no household or credential material")
    func publicRoute() throws {
        let url = try #require(DenWeb.settings(AssistantOnboardingHandoff.section, origin: Self.origin))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "https")
        #expect(components.host == "d.den.example")
        #expect(components.path == "/settings")
        #expect(components.fragment == "assistants")
        #expect(components.query == nil)
        #expect(components.user == nil)
        #expect(components.password == nil)
    }

    @Test("the Kid title-access handoff carries only the public title coordinate")
    func kidTitleAccessPublicRoute() throws {
        let title = MediaIdentifier(550, .movie)
        let url = try #require(KidTitleApprovalManagementHandoff.url(for: title, origin: Self.origin))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))

        #expect(components.scheme == "https")
        #expect(components.host == "d.den.example")
        #expect(components.path == "/movie/550")
        #expect(components.fragment == nil)
        #expect(components.query == nil)
        #expect(components.user == nil)
        #expect(components.password == nil)
    }

    @Test("a build with no Den Web has no handoff links")
    func noOrigin() {
        #expect(DenWeb.settings("assistants", origin: nil) == nil)
        #expect(KidTitleApprovalManagementHandoff.url(for: MediaIdentifier(550, .movie), origin: nil) == nil)
    }
}
