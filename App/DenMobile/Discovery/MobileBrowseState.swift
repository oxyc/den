import Foundation

/// Whether a Movies or Series tab has settled: its sources answered and its presentation was rebuilt from them.
struct MobileBrowseSettlement: Equatable {
    private(set) var sourcesSettled = false
    private(set) var presentationSettled = false
    var isSettled: Bool { sourcesSettled && presentationSettled }

    mutating func reset() { self = Self() }
    mutating func noteSourcesSettled() { sourcesSettled = true }
    mutating func notePresentationSettled() { presentationSettled = true }
}

/// What a tab's category rows are built from; a change to any part rebuilds them (`MobileBrowseDefinitionCache`).
struct MobileBrowseDefinitionKey: Hashable, Sendable {
    let authority: String
    let libraryIdentity: ObjectIdentifier
    let kind: String
    let contentRevision: Int
    let minimumYear: Int?
    let shelfIDs: [String]
    let atlasRevision: Int
    var hiddenGenres: [Int] = []
}
