@testable import DenLibraryClient
import DenKit
import Foundation
import Testing

@Suite("Mobile rotation key store")
struct HouseholdSessionRotationKeyStoreTests {
    @Test("successor adoption atomically replaces the complete session and is idempotent")
    func replacesExpectedSession() throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let original = try #require(HouseholdSession(
            host: "Living Room", hostDeviceID: nil,
            linkKey: Data(repeating: 1, count: 32), libraryKey: Data(repeating: 2, count: 32)
        ))
        let successorKey = Data(repeating: 3, count: 32)
        #expect(store.save(original))
        let keys = HouseholdSessionRotationKeyStore(store: store, expectedSession: original)

        try keys.installHouseholdKey(successorKey, replacing: original.libraryKey)
        try keys.installHouseholdKey(successorKey, replacing: original.libraryKey)

        let successor = try #require(HouseholdSession(rotatedLibraryKey: successorKey))
        #expect(store.load() == .session(successor))
        #expect(try keys.householdKeyIsInstalled(successorKey))
    }

    @Test("a competing session wins and is never overwritten")
    func refusesChangedSession() throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let original = try #require(HouseholdSession(recoveredLibraryKey: Data(repeating: 4, count: 32)))
        let competing = try #require(HouseholdSession(
            host: "Bedroom", hostDeviceID: nil,
            linkKey: Data(repeating: 5, count: 32), libraryKey: Data(repeating: 6, count: 32)
        ))
        #expect(store.save(original))
        let keys = HouseholdSessionRotationKeyStore(store: store, expectedSession: original)
        #expect(store.save(competing))

        #expect(throws: ProfileKeyResetHouseholdKeyError.currentKeyChanged) {
            try keys.installHouseholdKey(Data(repeating: 7, count: 32), replacing: original.libraryKey)
        }
        #expect(store.load() == .session(competing))
    }

    @Test("the adapter rejects a caller that names a different old key")
    func refusesWrongExpectedKey() throws {
        let secure = InMemorySecureStore()
        let store = HouseholdSessionStore(secure: secure)
        let original = try #require(HouseholdSession(recoveredLibraryKey: Data(repeating: 8, count: 32)))
        #expect(store.save(original))
        let keys = HouseholdSessionRotationKeyStore(store: store, expectedSession: original)

        #expect(throws: ProfileKeyResetHouseholdKeyError.invalidKey) {
            try keys.installHouseholdKey(
                Data(repeating: 9, count: 32), replacing: Data(repeating: 10, count: 32)
            )
        }
        #expect(store.load() == .session(original))
    }
}
