import Foundation
import Testing
@testable import DenKit

@Suite("Profile reset household key storage")
struct ProfileKeyResetHouseholdKeyStoreTests {
    private let old = Data(repeating: 1, count: 32)
    private let successor = Data(repeating: 2, count: 32)

    @Test("the tvOS adapter conditionally replaces and reads back the household key")
    func replaceAndReadBack() async throws {
        let secure = InMemorySecureStore([.libraryKey: old.base64EncodedString()])
        let keys = SecureStoreProfileKeyResetHouseholdKeys(secure: secure)

        #expect(try await keys.readHouseholdKey() == old)
        try await keys.installHouseholdKey(successor, replacing: old)
        #expect(try await keys.householdKeyIsInstalled(successor))
        #expect(secure.read(.libraryKey) == .value(successor.base64EncodedString()))
    }

    @Test("replaying an adopted successor is idempotent")
    func repeatedInstall() async throws {
        let secure = InMemorySecureStore([.libraryKey: successor.base64EncodedString()])
        let keys = SecureStoreProfileKeyResetHouseholdKeys(secure: secure)

        try await keys.installHouseholdKey(successor, replacing: old)
        #expect(try await keys.readHouseholdKey() == successor)
    }

    @Test("a missing or concurrently changed key is never overwritten")
    func staleExpectedKeyIsRefused() async throws {
        let winner = Data(repeating: 3, count: 32)
        for seed in [String?.none, winner.base64EncodedString()] {
            let secure = InMemorySecureStore(seed.map { [.libraryKey: $0] } ?? [:])
            let keys = SecureStoreProfileKeyResetHouseholdKeys(secure: secure)

            await #expect(throws: ProfileKeyResetHouseholdKeyError.currentKeyChanged) {
                try await keys.installHouseholdKey(successor, replacing: old)
            }
            #expect(secure.read(.libraryKey) == seed.map(SecureRead.value) ?? .missing)
        }
    }

    @Test("the adapter delegates its commit to the store's atomic replacement primitive")
    func replacementUsesAtomicStoreOperation() async throws {
        let winner = Data(repeating: 3, count: 32)
        let secure = RacingHouseholdSecureStore(current: old, winner: winner)
        let keys = SecureStoreProfileKeyResetHouseholdKeys(secure: secure)

        await #expect(throws: ProfileKeyResetHouseholdKeyError.currentKeyChanged) {
            try await keys.installHouseholdKey(successor, replacing: old)
        }
        #expect(secure.current == winner.base64EncodedString())
        #expect(secure.unconditionalWrites == 0)
        #expect(secure.conditionalReplacements == 1)
    }

    @Test("unreadable and malformed Keychain values fail closed")
    func invalidStorageFailsClosed() async throws {
        let malformed = InMemorySecureStore([.libraryKey: "not-a-key"])
        let malformedKeys = SecureStoreProfileKeyResetHouseholdKeys(secure: malformed)
        await #expect(throws: ProfileKeyResetHouseholdKeyError.invalidKey) {
            _ = try await malformedKeys.readHouseholdKey()
        }

        let failed = FailingHouseholdSecureStore()
        let failedKeys = SecureStoreProfileKeyResetHouseholdKeys(secure: failed)
        await #expect(throws: ProfileKeyResetHouseholdKeyError.storageUnavailable) {
            _ = try await failedKeys.readHouseholdKey()
        }
        #expect(failed.writes == 0)
    }

    @Test("journal storage and household credentials are independent dependencies")
    func independentStorage() async throws {
        let world = try ProfileResetWorld()
        let journalStore = InMemorySecureStore()
        let credentialStore = InMemorySecureStore([.libraryKey: old.base64EncodedString()])
        let backend = ProfileKeyResetBackend(
            http: world.edge, edgeURL: world.url, device: "separate-stores", journalStore: journalStore,
            householdKeys: SecureStoreProfileKeyResetHouseholdKeys(secure: credentialStore)
        )
        let observed = try await backend.observeHousehold(key: world.householdKey)
        let sequence = SeparateKeySequence()
        let sequenced = ProfileKeyResetExecutor(io: backend, randomKey: { sequence.next() },
                                                randomAttempt: { "abcdefabcdefabcdefabcdefabcdefab" })
        _ = try await sequenced.start(directory: observed.directory, householdKey: world.householdKey,
                                      fence: observed.fence)

        #expect(journalStore.hasValue(for: .profileKeyResetJournal))
        #expect(journalStore.read(.libraryKey) == .missing)
        #expect(credentialStore.read(.profileKeyResetJournal) == .missing)
        #expect(credentialStore.read(.libraryKey) == .value(old.base64EncodedString()))
    }

    #if canImport(Security)
    @Test("the Keychain store atomically replaces only the expected value")
    func keychainConditionalReplacement() {
        let secure = KeychainSecureStore(service: "fi.oxy.den.tests.\(UUID().uuidString)")
        let key = SecretKey.householdPlayCapability
        defer { secure.removeAll() }

        #expect(secure.replace("successor", replacing: "old", for: key) == .mismatch)
        #expect(secure.set("old", for: key))
        #expect(secure.replace("successor", replacing: "wrong", for: key) == .mismatch)
        #expect(secure.read(key) == .value("old"))
        #expect(secure.replace("successor", replacing: "old", for: key) == .replaced)
        #expect(secure.read(key) == .value("successor"))
        #expect(secure.replace("successor", replacing: "old", for: key) == .alreadyPresent)
    }
    #endif
}

private final class FailingHouseholdSecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var writes = 0

    func string(for key: SecretKey) -> String? { nil }
    func read(_ key: SecretKey) -> SecureRead { .failed }
    func set(_ value: String?, for key: SecretKey) -> Bool {
        lock.withLock { writes += 1 }
        return false
    }
    func removeAll() {}
}

private final class RacingHouseholdSecureStore: SecureStore, @unchecked Sendable {
    private let lock = NSLock()
    private let winner: String
    private var stored: String
    private(set) var unconditionalWrites = 0
    private(set) var conditionalReplacements = 0

    init(current: Data, winner: Data) {
        stored = current.base64EncodedString()
        self.winner = winner.base64EncodedString()
    }

    var current: String { lock.withLock { stored } }
    func string(for key: SecretKey) -> String? { lock.withLock { stored } }
    func read(_ key: SecretKey) -> SecureRead { lock.withLock { .value(stored) } }
    func set(_ value: String?, for key: SecretKey) -> Bool {
        lock.withLock {
            unconditionalWrites += 1
            if let value { stored = value }
        }
        return true
    }
    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        lock.withLock {
            conditionalReplacements += 1
            stored = winner
            return .mismatch
        }
    }
    func removeAll() {}
}

private final class SeparateKeySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var byte: UInt8 = 91

    func next() -> Data {
        lock.withLock {
            defer { byte += 1 }
            return Data(repeating: byte, count: 32)
        }
    }
}
