import DenKit
@testable import DenLibraryClient
import Testing

@MainActor
@Suite("Presentation provider generation")
struct PresentationProviderGenerationTests {
    @Test("provider replacement retires policy admissions but preserves exact approval leases")
    func replacementRetiresOnlyAdmissions() throws {
        let admitted = MediaIdentifier(550, .movie)
        let approved = MediaIdentifier(1396, .tv)
        let model = LibraryModel(store: InMemoryLibraryStore())
        let resolver = PairedTitleMetadataResolver()
        let scope = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: nil, unknownRatings: .allow), approved: [approved]
        )
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let expected = model.presentationAuthorityRevision(for: admitted)
        let admittedLease = try #require(model.admitPresentation(admitted, scope: scope, ifCurrent: expected))
        let approvedLease = try #require(model.presentationLease(for: approved))

        let change = try #require(model.retirePresentationAdmissions(scope: scope))

        #expect(change.revokedTitles == Set([admitted]))
        #expect(!model.permitsPresentation(admittedLease))
        #expect(model.permitsPresentation(approvedLease), "exact approval authority does not depend on Atlas")
        #expect(model.retirePresentationAdmissions(scope: scope) == nil, "an identical replacement is a no-op")
    }
}
