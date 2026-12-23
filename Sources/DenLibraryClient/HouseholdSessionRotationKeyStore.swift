import DenKit
import Foundation

/// Adapts DenKit's household-key installation boundary to mobile's complete, device-only session record.
///
/// The exact session that authorized rotation is captured at construction. Installing a successor therefore drops
/// retired pairing provenance and cannot overwrite a pairing, recovery, or rotation that won while this operation
/// was in flight.
struct HouseholdSessionRotationKeyStore: ProfileKeyResetHouseholdKeyStore {
    private let store: HouseholdSessionStore
    private let expectedSession: HouseholdSession

    init(store: HouseholdSessionStore, expectedSession: HouseholdSession) {
        self.store = store
        self.expectedSession = expectedSession
    }

    func readHouseholdKey() throws -> Data? {
        switch store.load() {
        case .session(let session): return session.libraryKey
        case .missing: return nil
        case .unavailable, .corrupt: throw ProfileKeyResetHouseholdKeyError.storageUnavailable
        }
    }

    func installHouseholdKey(_ successor: Data, replacing expectedOld: Data) throws {
        guard successor.count == 32, expectedOld.count == 32,
              expectedOld == expectedSession.libraryKey,
              let replacement = HouseholdSession(rotatedLibraryKey: successor) else {
            throw ProfileKeyResetHouseholdKeyError.invalidKey
        }
        switch store.replace(expected: expectedSession, with: replacement) {
        case .replaced:
            return
        case .stale(let current) where current == replacement:
            return
        case .writeFailed(readback: .session(let current)) where current == replacement:
            return
        case .stale:
            throw ProfileKeyResetHouseholdKeyError.currentKeyChanged
        case .missing, .unavailable, .corrupt, .writeFailed:
            throw ProfileKeyResetHouseholdKeyError.storageUnavailable
        }
    }

    func householdKeyIsInstalled(_ expected: Data) throws -> Bool {
        guard expected.count == 32 else { throw ProfileKeyResetHouseholdKeyError.invalidKey }
        return try readHouseholdKey() == expected
    }
}
