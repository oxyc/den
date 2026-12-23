import Testing
@testable import DenKit

/// M0-00 AC1 — proves the headless `swift test` inner loop runs a DenKit test green.
@Suite("Harness")
struct HarnessTests {
    @Test("DenKit runs headless under swift test")
    func test_harness_denkitRuns() {
        #expect(DenKit.ping() == "den-ok")
        #expect(DenKit.version == "0.1.0")
    }
}
