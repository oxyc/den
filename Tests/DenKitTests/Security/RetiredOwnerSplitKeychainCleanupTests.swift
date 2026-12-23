#if canImport(Security)
import Foundation
import Security
import Testing
@testable import DenKit

@Suite("Retired Owner-split Keychain cleanup", .serialized)
struct RetiredOwnerSplitKeychainCleanupTests {
    @Test("queries only the exact retired classes")
    func exactQueries() {
        let active = "fi.oxy.den.tests.\(UUID().uuidString)"
        let candidate = "\(active).owner-split"
        let store = KeychainSecureStore(service: active)
        var queries: [[String: Any]] = []

        #expect(store.removeRetiredOwnerSplitSecrets(candidateService: candidate) {
            queries.append($0)
            return errSecItemNotFound
        })
        #expect(queries.count == 3)
        #expect(queries.filter { $0[kSecAttrService as String] as? String == active }.count == 2)
        #expect(queries.prefix(2).allSatisfy {
            $0[kSecAttrAccount as String] as? String == "ownerSplitJournal"
        })
        #expect(queries[0][kSecAttrSynchronizable as String] as? Bool == false)
        #expect(queries[1][kSecAttrSynchronizable as String] as? Bool == true)
        #expect(queries[2][kSecAttrService as String] as? String == candidate)
        #expect(queries[2][kSecAttrAccount as String] == nil)
        #expect(queries[2][kSecAttrSynchronizable as String] as? Bool == false)
    }

    @Test("seeded retired items are removed while current secrets survive")
    func seededKeychain() throws {
        let active = "fi.oxy.den.tests.\(UUID().uuidString)"
        let candidate = "\(active).owner-split"
        let store = KeychainSecureStore(service: active)
        defer {
            SecItemDelete(serviceQuery(active) as CFDictionary)
            SecItemDelete(serviceQuery(candidate) as CFDictionary)
        }

        try add(service: active, account: "ownerSplitJournal", value: "journal", synchronizable: false)
        try add(service: candidate, account: "attempt-reference", value: "candidate", synchronizable: false)
        try add(service: active, account: "libraryKey", value: "current", synchronizable: false)

        #expect(store.removeRetiredOwnerSplitSecrets(candidateService: candidate, delete: deleteForTest))
        #expect(status(service: active, account: "ownerSplitJournal", synchronizable: false) == errSecItemNotFound)
        #expect(status(service: candidate, account: "attempt-reference", synchronizable: false) == errSecItemNotFound)
        #expect(status(service: active, account: "libraryKey", synchronizable: false) == errSecSuccess)
        #expect(store.removeRetiredOwnerSplitSecrets(candidateService: candidate, delete: deleteForTest),
                "missing retired items stay idempotent")
    }

    @Test("a failed delete stays incomplete and retries")
    func failureRetries() throws {
        let suite = "fi.oxy.den.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var attempts = 0

        #expect(!RetiredOwnerSplitKeychainCleanup.runIfNeeded(defaults: defaults) {
            attempts += 1
            return false
        })
        #expect(!defaults.bool(forKey: RetiredOwnerSplitKeychainCleanup.completionKey))
        #expect(RetiredOwnerSplitKeychainCleanup.runIfNeeded(defaults: defaults) {
            attempts += 1
            return true
        })
        #expect(attempts == 2)
        #expect(defaults.bool(forKey: RetiredOwnerSplitKeychainCleanup.completionKey))
        #expect(RetiredOwnerSplitKeychainCleanup.runIfNeeded(defaults: defaults) {
            Issue.record("completed cleanup must not touch Keychain again")
            return false
        })
    }

    @Test("the public cleanup refuses the mobile service identity")
    func mobileServiceIsExcluded() {
        let mobile = KeychainSecureStore(service: DenBuildIdentity.mobileKeychainService)
        #expect(!mobile.removeRetiredOwnerSplitSecrets())
    }

    private func add(service: String, account: String, value: String, synchronizable: Bool) throws {
        var query = serviceQuery(service)
        query[kSecAttrAccount as String] = account
        query[kSecAttrSynchronizable as String] = synchronizable ? kCFBooleanTrue : kCFBooleanFalse
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecValueData as String] = Data(value.utf8)
        let result = SecItemAdd(query as CFDictionary, nil)
        try #require(result == errSecSuccess)
    }

    private func status(service: String, account: String, synchronizable: Bool) -> OSStatus {
        var query = serviceQuery(service)
        query[kSecAttrAccount as String] = account
        query[kSecAttrSynchronizable as String] = synchronizable ? kCFBooleanTrue : kCFBooleanFalse
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    private func serviceQuery(_ service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
    }

    /// The command-line test host has no iCloud Keychain entitlement, so Security rejects even a lookup for a
    /// synchronizable item. The exact-query test above covers that branch; this seeded test exercises real deletion
    /// for the two device-only classes the host can create.
    private func deleteForTest(_ query: [String: Any]) -> OSStatus {
        if query[kSecAttrSynchronizable as String] as? Bool == true { return errSecItemNotFound }
        return SecItemDelete(query as CFDictionary)
    }
}
#endif
