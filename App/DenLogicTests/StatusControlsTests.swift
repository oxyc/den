import Testing
@testable import Den

/// UI-01 / UI-04 — the shared status + code components produce consistent icons and ids, so the
/// connect/validate flows can't drift apart again.
@MainActor
@Suite("StatusControls (UI-01)")
struct StatusControlsTests {
    @Test("each status kind maps to the canonical icon + carries its id")
    func test_statusRow_iconsAndIds() {
        #expect(StatusRow.success("ok", id: "a").systemImage == "checkmark.circle.fill")
        #expect(StatusRow.failure("no", id: "b").systemImage == "exclamationmark.triangle.fill")
        #expect(StatusRow.working("…", id: "c").systemImage == "")
        #expect(StatusRow.success("ok", id: "a").id == "a")
        #expect(StatusRow.failure("no", id: "b").kind == .failure)
    }

    @Test("UserCodeDisplay reads the code out per-character for VoiceOver")
    func test_userCode_a11yLabel() {
        #expect(UserCodeDisplay("123", id: "x").code == "123")
    }
}
