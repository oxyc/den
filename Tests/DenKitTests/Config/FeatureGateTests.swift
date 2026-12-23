import Testing
@testable import DenKit

@Suite("Feature gate (M3-05)")
struct FeatureGateTests {
    private func config(addon: Bool? = nil) -> RemoteConfig {
        var features: [String: Bool] = [:]
        if let addon { features[Feature.addonModule] = addon }
        return RemoteConfig(minSupportedVersion: SemanticVersion(0, 0, 0),
                            recommendedVersion: nil, features: features, notice: nil)
    }

    @Test("addon module needs compile flag AND remote on")
    func test_addonModule() {
        #expect(FeatureGate.addonModuleEnabled(compiledIn: true, remoteConfig: config()))          // default on
        #expect(FeatureGate.addonModuleEnabled(compiledIn: false, remoteConfig: config()) == false) // compiled out
        #expect(FeatureGate.addonModuleEnabled(compiledIn: true, remoteConfig: config(addon: false)) == false) // killed
    }
}
