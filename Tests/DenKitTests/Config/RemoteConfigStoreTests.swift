import Foundation
import Testing
@testable import DenKit

@Suite("RemoteConfigStore")
struct RemoteConfigStoreTests {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("den-config-\(UUID().uuidString).json")
    }

    @Test("a saved config reads back unchanged")
    func roundTrip() {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let config = RemoteConfig(
            minSupportedVersion: SemanticVersion(1, 2, 3), recommendedVersion: SemanticVersion(2, 0, 0),
            features: [Feature.profiles: true, Feature.addonModule: false],
            notice: ConfigNotice(message: "Maintenance", level: "warning"))
        let store = RemoteConfigStore(url: url)
        store.save(config)
        #expect(store.load() == config)
    }

    @Test("no file, or an unreadable one, is no saved config rather than a permissive one")
    func missingOrCorruptIsNil() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(RemoteConfigStore(url: url).load() == nil)
        try Data("not json".utf8).write(to: url)
        #expect(RemoteConfigStore(url: url).load() == nil)
    }
}
