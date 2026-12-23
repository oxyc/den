import Testing
@testable import Den

@Suite("Mobile assistant refresh intent")
struct MobileAssistantRefreshIntentTests {
    @Test("only the initial screen read may join an existing presentation read")
    func supersession() {
        #expect(!MobileAssistantRefreshIntent.initial.supersedes)
        #expect(MobileAssistantRefreshIntent.user.supersedes)
        #expect(MobileAssistantRefreshIntent.foreground.supersedes)
        #expect(MobileAssistantRefreshIntent.mutationReadback.supersedes)
    }

    @Test("user refresh is fresh while Web return joins the root foreground pass")
    func synchronization() {
        #expect(MobileAssistantRefreshIntent.initial.syncMode == .none)
        #expect(MobileAssistantRefreshIntent.user.syncMode == .fresh)
        #expect(MobileAssistantRefreshIntent.foreground.syncMode == .foreground)
        #expect(MobileAssistantRefreshIntent.mutationReadback.syncMode == .none)
    }
}
