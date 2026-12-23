#if canImport(Security)
import Foundation
import Testing
@testable import DenKit

@Suite("Keychain journal atomicity", .serialized)
struct KeychainSecureStoreAtomicityTests {
    @Test("three stale owners cannot replace or delete the winner")
    func threeStaleOwnersChooseOneCommit() async {
        let secure = KeychainSecureStore(service: "fi.oxy.den.tests.\(UUID().uuidString)")
        let key = SecretKey.kidProfileCreationJournal
        defer { secure.removeAll() }

        for round in 0..<8 {
            #expect(secure.set("old-\(round)", for: key))
            let committed = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
                group.addTask {
                    secure.replace("first-\(round)", replacing: "old-\(round)", for: key) == .replaced
                }
                group.addTask {
                    secure.replace("second-\(round)", replacing: "old-\(round)", for: key) == .replaced
                }
                group.addTask {
                    secure.remove(replacing: "old-\(round)", for: key) == .removed
                }
                var count = 0
                for await won in group where won { count += 1 }
                return count
            }
            #expect(committed == 1)
            let final = secure.read(key)
            #expect(final == .missing || final == .value("first-\(round)") || final == .value("second-\(round)"))
        }
    }
}
#endif
