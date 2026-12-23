import Testing
@testable import Den

/// AUD-07 — the non-recycling vertical grid is capped so it doesn't build hundreds of cells.
@MainActor
@Suite("Vertical grid cap")
struct VerticalGridTests {
    @Test("caps a large wall to a bounded count; leaves a small one untouched")
    func test_verticalGrid_caps() {
        let big = Array(0..<200)
        #expect(VerticalGrid.capped(big).count == VerticalGrid.cellCap)   // bounded, not all 200
        #expect(VerticalGrid.capped(Array(0..<10)).count == 10)           // small wall unchanged
    }

    @Test("an explicit facet change resets focus even when the first item is unchanged")
    func contentIdentityResetsFocus() {
        #expect(FocusMemoryContentChange.isFresh(previousItems: [1, 2, 3], items: [1, 3],
                                                 previousIdentity: "all", identity: "movies"))
        #expect(!FocusMemoryContentChange.isFresh(previousItems: [1, 2], items: [1, 2, 3],
                                                  previousIdentity: "movies", identity: "movies"))
    }
}
