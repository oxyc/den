import DenKit
@testable import DenLibraryClient
import Testing

@Suite("Paired household activity gate")
struct HouseholdLibraryActivityPolicyTests {
    @Test("no fresh authenticated control observation stays closed")
    func unauthenticated() {
        #expect(HouseholdLibraryActivityPolicy(authenticated: nil) == .awaitingAuthenticatedControl)
    }

    @Test("only an authenticated absent directory enables legacy activity")
    func legacy() {
        let snapshot = ProfileDirectorySnapshot(state: .absent, generation: "generation-1")
        #expect(HouseholdLibraryActivityPolicy(authenticated: snapshot) == .legacyHousehold)
    }

    @Test("a valid directory requires an explicit profile selection")
    func profiles() {
        #expect(HouseholdLibraryActivityPolicy(authenticatedTopology: .valid) == .profileSelectionRequired)
    }

    @Test("an invalid directory never falls back to legacy activity")
    func invalid() {
        let snapshot = ProfileDirectorySnapshot(state: .invalid, generation: "generation-1")
        #expect(HouseholdLibraryActivityPolicy(authenticated: snapshot) == .invalidProfileDirectory)
    }
}
