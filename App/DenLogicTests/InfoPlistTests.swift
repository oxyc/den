import Testing
@testable import Den
import Foundation

/// AUD-12 — the shipped Info.plist declares the local-network usage so LAN sources work on device.
@MainActor
@Suite("Info.plist device readiness")
struct InfoPlistTests {
    @Test("NSLocalNetworkUsageDescription is present")
    func test_localNetworkUsageDescription() {
        let value = Bundle.main.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String
        #expect(value?.isEmpty == false, "LAN sources silently fail on a real Apple TV without this")
    }
}
