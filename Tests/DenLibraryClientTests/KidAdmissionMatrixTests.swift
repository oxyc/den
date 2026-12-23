import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// "May this Kid see this title", decided by the shared ladder: `PairedTitleMetadataResolver` then the library's
/// presentation admission. iOS asks it through `PairedLibrarySession`; tvOS through `ProfileSession.presentationLease`
/// (`AppModel.contentPolicyDecision`), whose run of the same matrix is `KidPolicyEnforcementTests.kidAdmissionMatrix`.
@MainActor
@Suite("Kid admission matrix")
struct KidAdmissionMatrixTests {
    /// Atlas's answer per movie id; a missing id is Atlas unavailable.
    nonisolated static let evidence: [Int: AtlasTitleMaturity] = [
        1: AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: true),
        2: AtlasTitleMaturity(minimumAge: 16, ratings: [], eligible: false),
        3: AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: false),
        4: AtlasTitleMaturity(minimumAge: nil, ratings: [], eligible: true),
        5: AtlasTitleMaturity(minimumAge: nil, ratings: [], eligible: nil),
        6: AtlasTitleMaturity(minimumAge: 7, ratings: [], eligible: nil),
    ]

    struct Row: Sendable, CustomTestStringConvertible {
        let title: Int
        let approved: Bool
        let unknownRatings: ProfileDirectory.UnknownRatings
        let admits: Bool
        let note: String
        var testDescription: String { "\(note) [\(unknownRatings.rawValue)]" }
    }

    /// A Kid with a ceiling of 12. `unknownRatings` is the Owner's setting for titles Atlas can't rate.
    nonisolated static let rows: [Row] = [
        Row(title: 1, approved: false, unknownRatings: .block, admits: true, note: "7+, in the Kid audience"),
        Row(title: 2, approved: false, unknownRatings: .block, admits: false, note: "16+, over the ceiling"),
        Row(title: 3, approved: false, unknownRatings: .block, admits: false, note: "7+, Atlas audience veto"),
        Row(title: 4, approved: false, unknownRatings: .block, admits: true, note: "unrated, made for children"),
        Row(title: 5, approved: false, unknownRatings: .block, admits: false, note: "unrated, no audience answer"),
        Row(title: 5, approved: false, unknownRatings: .allow, admits: true, note: "unrated, no audience answer"),
        Row(title: 6, approved: false, unknownRatings: .block, admits: false, note: "7+ from an Atlas without eligible"),
        Row(title: 6, approved: false, unknownRatings: .allow, admits: true, note: "7+ from an Atlas without eligible"),
        Row(title: 7, approved: false, unknownRatings: .block, admits: false, note: "Atlas unavailable"),
        Row(title: 7, approved: false, unknownRatings: .allow, admits: true, note: "Atlas unavailable"),
        Row(title: 2, approved: true, unknownRatings: .block, admits: true, note: "16+, Owner-approved for this Kid"),
        Row(title: 7, approved: true, unknownRatings: .block, admits: true, note: "Atlas unavailable, Owner-approved"),
    ]

    @Test("the shared ladder admits exactly the matrix", arguments: rows)
    func sharedLadder(_ row: Row) async throws {
        let id = MediaIdentifier(row.title, .movie)
        let resolver = PairedTitleMetadataResolver(maturity: { id, _ in Self.evidence[id.id.rawValue] })
        _ = resolver.activateKid(identity: "kid", policy: .init(maximumAge: 12, unknownRatings: row.unknownRatings),
                                 approved: row.approved ? [id] : [])
        let library = LibraryModel(store: InMemoryLibraryStore())
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let expected = library.presentationAuthorityRevision(for: id)

        let authorized = await resolver.authorizes(id)
        if authorized, let scope = resolver.currentScope() {
            library.admitPresentation(id, scope: scope, ifCurrent: expected)
        }
        #expect(authorized == row.admits)
        #expect(library.permitsPresentation(id) == row.admits)
    }
}
