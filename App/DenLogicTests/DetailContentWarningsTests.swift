import DenKit
import Testing
@testable import Den

/// CW-01 — the Detail page resolves doesthedogdie content warnings via the injected provider and shows
/// only the confirmed, spoiler-safe ones. Uses the deterministic mock discovery + warnings.
@MainActor
@Suite("Content warnings on Detail (CW-01)")
struct DetailContentWarningsTests {
    @Test("load() surfaces the confirmed non-spoiler warning, hides the spoiler one")
    func test_detail_resolvesWarnings() async {
        let model = DetailModel(id: MediaIdentifier(1, .movie), discovery: MockDiscovery(),
                                warnings: MockContentWarnings())
        await model.load()
        // MockContentWarnings returns "dogs dying" (confirmed, non-spoiler) + "a child dying" (confirmed,
        // spoiler). The section shows only the non-spoiler one by default.
        #expect(model.contentWarnings.map(\.displayName) == ["dogs dying"])
    }

    @Test("no provider (no key) → no warnings, no crash")
    func test_detail_noKey() async {
        let model = DetailModel(id: MediaIdentifier(1, .movie), discovery: MockDiscovery(),
                                warnings: NoContentWarnings())
        await model.load()
        #expect(model.contentWarnings.isEmpty)
    }
}
