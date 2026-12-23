import Foundation
import Testing
@testable import DenKit

/// `UserDefaults.decodeQuarantining` — stored state that no longer decodes is kept aside before the caller
/// starts empty, because the caller's next write replaces the original and would erase the only evidence.
@Suite("UserDefaults quarantine decode")
struct UserDefaultsQuarantineTests {
    private struct Entry: Codable, Equatable {
        let id: Int
        let name: String
    }

    private func defaults() -> UserDefaults {
        let suite = "den.test.quarantine.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("nothing stored is nil and quarantines nothing; a decodable value comes back as stored")
    func test_absentAndValid() throws {
        let defaults = defaults()
        #expect(defaults.decodeQuarantining([Entry].self, forKey: "k") == nil)
        #expect(defaults.object(forKey: "k.undecodable") == nil)
        defaults.set(try JSONEncoder().encode([Entry(id: 1, name: "a")]), forKey: "k")
        #expect(defaults.decodeQuarantining([Entry].self, forKey: "k") == [Entry(id: 1, name: "a")])
        #expect(defaults.object(forKey: "k.undecodable") == nil)
    }

    @Test("bytes that no longer decode are copied aside, and only the first failure is kept")
    func test_quarantine() {
        let defaults = defaults()
        let original = Data(#"[{"id":1}]"#.utf8)   // written before `name` became required
        defaults.set(original, forKey: "k")
        #expect(defaults.decodeQuarantining([Entry].self, forKey: "k") == nil)
        #expect(defaults.data(forKey: "k.undecodable") == original)
        #expect(defaults.data(forKey: "k") == original, "the original is left for the caller's next write")

        defaults.set(Data("not json".utf8), forKey: "k")
        #expect(defaults.decodeQuarantining([Entry].self, forKey: "k") == nil)
        #expect(defaults.data(forKey: "k.undecodable") == original, "a later failure must not overwrite the evidence")
    }
}
