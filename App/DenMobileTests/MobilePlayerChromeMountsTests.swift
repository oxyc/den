@testable import Den
import Testing

/// The countdown itself is DenKit's `AutoSkipPolicy` (`AutoSkipPolicyTests`); this is where the touch player mounts it.
@Suite("Mobile player skip chrome")
struct MobilePlayerChromeMountsTests {
    @Test("both mobile playback paths mount skip actions and only Aether mounts software transport")
    func playerChromePaths() {
        let avPlayer = MobilePlayerChromeMounts(usesAether: false)
        let aether = MobilePlayerChromeMounts(usesAether: true)
        #expect(avPlayer.skipActions && !avPlayer.universalTransport)
        #expect(aether.skipActions && aether.universalTransport)
    }
}
