@testable import Den
import AetherEngine
import Testing

/// The iPhone/iPad app forwards AetherEngine's diagnostics into DenLog at launch, as tvOS does. Its AirPlay decisions
/// are logged only there, so without the forward a device log said nothing of an AirPlay attempt.
@Suite("Mobile engine log")
struct MobileEngineLogTests {
    @Test("the hosting app installs the engine log handler at launch")
    func engineLogIsForwarded() {
        #expect(EngineLog.handler != nil)
    }
}
