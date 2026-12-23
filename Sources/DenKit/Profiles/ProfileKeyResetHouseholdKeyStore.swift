import Foundation

/// The local household-credential boundary used by profile key reset.
///
/// A reset journal and an installed household credential have different lifetimes and may live in different
/// containers (for example, a device-only journal beside one atomic mobile session). Keeping this seam independent
/// from `SecureStore` lets every shell replace its complete credential without teaching DenKit its storage shape.
public protocol ProfileKeyResetHouseholdKeyStore: Sendable {
    /// The currently installed household key, or nil only when no household credential is installed.
    func readHouseholdKey() async throws -> Data?

    /// Atomically, from this store's point of view, install `successor` only when `expectedOld` is still installed.
    /// Repeating the call after `successor` was installed is success. Any third value must be preserved and refused.
    func installHouseholdKey(_ successor: Data, replacing expectedOld: Data) async throws

    /// Read back whether this exact household key is installed.
    func householdKeyIsInstalled(_ expected: Data) async throws -> Bool
}

public enum ProfileKeyResetHouseholdKeyError: Error, Equatable, Sendable {
    case invalidKey
    case storageUnavailable
    case currentKeyChanged
}

/// The Apple TV adapter for the existing `.libraryKey` Keychain item. Actor isolation serializes this process and
/// `SecureStore.replace` makes the expected-old comparison part of the Keychain commit, so a competing delivery is
/// preserved rather than overwritten. The reset journal remains intact whenever that conditional commit refuses.
actor SecureStoreProfileKeyResetHouseholdKeys: ProfileKeyResetHouseholdKeyStore {
    private let secure: any SecureStore

    init(secure: any SecureStore) {
        self.secure = secure
    }

    func readHouseholdKey() throws -> Data? {
        switch secure.read(.libraryKey) {
        case .missing:
            return nil
        case .failed:
            throw ProfileKeyResetHouseholdKeyError.storageUnavailable
        case .value(let encoded):
            guard let key = Data(base64Encoded: encoded), key.count == 32 else {
                throw ProfileKeyResetHouseholdKeyError.invalidKey
            }
            return key
        }
    }

    func installHouseholdKey(_ successor: Data, replacing expectedOld: Data) throws {
        guard successor.count == 32, expectedOld.count == 32 else {
            throw ProfileKeyResetHouseholdKeyError.invalidKey
        }
        switch secure.replace(
            successor.base64EncodedString(), replacing: expectedOld.base64EncodedString(), for: .libraryKey
        ) {
        case .replaced, .alreadyPresent:
            guard try readHouseholdKey() == successor else {
                throw ProfileKeyResetHouseholdKeyError.storageUnavailable
            }
        case .mismatch:
            throw ProfileKeyResetHouseholdKeyError.currentKeyChanged
        case .failed:
            throw ProfileKeyResetHouseholdKeyError.storageUnavailable
        }
    }

    func householdKeyIsInstalled(_ expected: Data) throws -> Bool {
        guard expected.count == 32 else { throw ProfileKeyResetHouseholdKeyError.invalidKey }
        return try readHouseholdKey() == expected
    }
}
