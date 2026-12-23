import DenKit
@testable import DenLibraryClient
import Testing

@Suite("Paired assistant presentation")
struct PairedAssistantConnectionTests {
    @Test("one opaque connection combines change, read, and play authority")
    func combinesCapabilities() throws {
        let id = "d7047d7faa4c6f77e1919c132bb6bd9f"
        let connections = AssistantConnections(
            grants: [AssistantGrant(grant: id, client: "ChatGPT", state: .active)],
            reads: [AssistantRead(grant: id, client: "ChatGPT", state: .active)],
            plays: [AssistantRead(grant: id, client: "ChatGPT", state: .expired)]
        )

        let projected = try #require(PairedAssistantConnection.project(connections).first)
        #expect(projected.id == id)
        #expect(projected.client == "ChatGPT")
        #expect(projected.capabilities == [.changeLibrary, .readLibrary, .playOnTV])
        #expect(projected.states == [.active, .expired])
        #expect(projected.state(for: .changeLibrary) == .active)
        #expect(projected.state(for: .readLibrary) == .active)
        #expect(projected.state(for: .playOnTV) == .expired)
        #expect(projected.isRevocable)
    }

    @Test("revoked read-only assistants remain visible but cannot be revoked again")
    func revokedReadOnly() throws {
        let id = "00112233445566778899aabbccddeeff"
        let projected = try #require(PairedAssistantConnection.project(AssistantConnections(
            reads: [AssistantRead(grant: id, client: nil, state: .revoked)]
        )).first)

        #expect(projected.capabilities == [.readLibrary])
        #expect(projected.states == [.revoked])
        #expect(!projected.isRevocable)
    }

    @Test("connections are stable and sorted by opaque id")
    func stableOrdering() {
        let connections = AssistantConnections(grants: [
            AssistantGrant(grant: "b", client: "B", state: .active),
            AssistantGrant(grant: "a", client: "A", state: .active),
        ])
        #expect(PairedAssistantConnection.project(connections).map(\.id) == ["a", "b"])
    }
}
