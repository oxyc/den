import Foundation
import Synchronization

/// Typed keys for runtime secrets (CC-07). All secrets live in the Keychain — iCloud-synchronized, except
/// what `isDeviceOnly` keeps on this device — never `UserDefaults`/logs.
public enum SecretKey: String, Sendable, CaseIterable {
    case tmdbAPIKey
    case omdbAPIKey
    /// The user's doesthedogdie.com API key (content warnings, BYOK).
    case doesTheDogDieKey
    /// SIMKL access token (TRACK-01). SIMKL tokens never expire → no refresh token.
    case simklAccessToken
    case jellyfinToken
    case plexToken
    case parentalPIN
    /// A newly created PIN that must not authorize Profiles until its exact stamped household row is read back
    /// from den-edge. Device-only: this is local delivery bookkeeping, never another household credential.
    case profilesPINDeliveryPending
    /// One in-flight persistent Kid creation journal. It contains the new profile's random library key and every
    /// planner state needed to resume an authorized attempt after a crash, so it never leaves this device's Keychain.
    case kidProfileCreationJournal
    /// Immutable first checkpoint for the in-flight Kid creation. It is device-only and independently recoverable
    /// if the mutable journal's Keychain value is truncated.
    case kidProfileCreationRecovery
    /// The one in-flight compound profile key reset (profiles-v1 §9). It holds the old household and profile keys
    /// and every provisional successor key until the successor is adopted, so it never leaves this device's Keychain.
    case profileKeyResetJournal
    /// A parental PIN another device wrote to the library log over this TV's own, waiting for the current PIN to be
    /// entered here (an empty string for a cleared PIN).
    case pendingParentalPIN
    /// Media servers another device wrote to the library log that this TV hasn't taken, with their tokens (JSON):
    /// refused by the server here, or not yet reachable.
    case heldServers
    /// The Den Companion device-link secret (EPIC-companion-phone): after pairing, the phone and
    /// the TV both hold this; the phone pushes to `/inbox/<key>` and the TV drains it.
    case companionInboxKey
    /// The iOS app's household access: either a complete pairing handover or a library key opened by recovery.
    /// One device-only item makes adopting access atomic across a crash and prevents either capability from
    /// following the user to another installation through iCloud Keychain.
    case mobileHouseholdSession
    /// This installation's explicit decisions for addon URLs offered by the encrypted household `plugins` group.
    /// One device must never inherit another device's approval: an addon sees every title resolved through it and
    /// may embed a debrid credential in its install URL. The complete state is one atomic JSON Keychain value.
    case mobileAddonApprovalState
    /// This TV's household play capability together with the library id it belongs to. Device-only: another Apple
    /// device must not impersonate this TV's queue, and the capability must never enter UserDefaults.
    case householdPlayCapability
    /// The key of the retired settings backup (SYNC-04d), which the record log replaced (issue #12). No longer
    /// read or written; kept so a stored item still has a name.
    case configSyncSecret
    /// The installed addon manifest URLs (a JSON array). An install URL is a credential — it can carry a
    /// debrid token or an API key in its path — so the list lives here rather than in UserDefaults.
    case addonManifestURLs
    /// This iPhone/iPad installation's separate local-only add-ons. Unlike the Apple TV add-on list above, these
    /// must not follow the Apple ID to another mobile installation through iCloud Keychain.
    case mobileLocalAddonManifestURLs
    /// Addons a linked phone offered that this TV hasn't approved yet (JSON array).
    case pendingAddonURLs
    /// Addons offered and declined, so they aren't offered again (JSON array).
    case declinedAddonURLs
    /// The library key (base64, 32 bytes) the record log's rows are keyed and sealed with (den-spec
    /// wire/library-v2.md). iCloud-Keychain-synced, so the user's Apple TVs share one library.
    case libraryKey
    /// A move of the library to another key under way, or cut short (JSON `{"from", "to"}`, both base64 library keys;
    /// den-spec library-v4 §12): kept before the new library gets its first row, so a crash after the old one is deleted doesn't
    /// lose the library. This TV's alone: the other TVs follow `libraryKey` only once the move is done.
    case libraryKeyPending
    /// Moves whose outcome den-edge couldn't prove (JSON array of the `libraryKeyPending` shape): the old library is
    /// gone, naming no successor, so each new key may be the only key to a library. Kept apart from
    /// `libraryKeyPending` so they never block a later move, and adopted only when the person chooses to.
    case libraryKeyHeld
    /// The Cloudflare Access service token (id and secret) that lets a TV away from home reach the addons'
    /// public names. Synced through the library's `keys` group.
    case cfAccessClientID
    case cfAccessClientSecret
    /// The addons this TV has reported to the library log's `plugins` group (JSON array), so one it no longer
    /// wants goes out as removed. Install URLs are credentials, so this isn't kept in UserDefaults.
    case reportedAddonURLs

    /// Kept in this device's Keychain only, never iCloud's: what belongs to this TV alone. A linked device's inbox
    /// is the TV it linked to — another TV on the same Apple ID draining it would take this one's messages — and
    /// the addons this TV reported are its own bookkeeping, as are a PIN change waiting for this TV's PIN and the
    /// servers this TV hasn't taken, and a library move it started.
    public var isDeviceOnly: Bool {
        self == .companionInboxKey || self == .mobileHouseholdSession || self == .mobileAddonApprovalState
            || self == .mobileLocalAddonManifestURLs
            || self == .householdPlayCapability
            || self == .reportedAddonURLs || self == .pendingParentalPIN
            || self == .profilesPINDeliveryPending || self == .heldServers
            || self == .kidProfileCreationJournal || self == .kidProfileCreationRecovery
            || self == .profileKeyResetJournal
            || self == .libraryKeyPending || self == .libraryKeyHeld
    }
}

/// A secret read that can tell "not there" from "couldn't ask". A caller that creates a secret when none
/// exists must only do so on `.missing` — treating a failed read as absence mints a replacement over the
/// real one.
public enum SecureRead: Equatable, Sendable {
    case value(String)
    case missing
    case failed
}

/// The seam for reading/writing runtime secrets. The app backs this with the real
/// Keychain (`kSecClassGenericPassword`, `kSecAttrSynchronizable` for iCloud); tests
/// and the local-only fallback use `InMemorySecureStore`.
public protocol SecureStore: Sendable {
    var coordinationNamespace: String { get }
    func string(for key: SecretKey) -> String?
    func read(_ key: SecretKey) -> SecureRead
    /// `nil` deletes the item.
    @discardableResult
    func set(_ value: String?, for key: SecretKey) -> Bool
    /// Atomically inserts a value only when the item is absent. Production stores must not implement this as a
    /// read followed by an update: pairing and recovery can otherwise replace one another at their commit point.
    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert
    /// Replace one exact value without overwriting a value installed by a competing writer.
    /// Persistent stores must make the comparison part of the storage commit; a read followed by `set` is unsafe.
    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace
    /// Delete one exact value without removing a value installed by a competing writer.
    func remove(replacing expected: String, for key: SecretKey) -> SecureRemove
    func removeAll()
}

public enum SecureInsert: Equatable, Sendable { case inserted, present, failed }
public enum SecureReplace: Equatable, Sendable { case replaced, alreadyPresent, mismatch, failed }
public enum SecureRemove: Equatable, Sendable { case removed, mismatch, failed }

public extension SecureStore {
    var coordinationNamespace: String { String(reflecting: type(of: self)) }

    func hasValue(for key: SecretKey) -> Bool {
        !(string(for: key) ?? "").isEmpty
    }

    /// Stores that can't fail a read (in memory) report absence as `.missing`.
    func read(_ key: SecretKey) -> SecureRead {
        string(for: key).map { .value($0) } ?? .missing
    }

    /// Compatibility implementation for test doubles. Real persistent stores override this with their atomic add.
    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        switch read(key) {
        case .value: .present
        case .failed: .failed
        case .missing: set(value, for: key) ? .inserted : .failed
        }
    }

    /// Compatibility stores fail closed. A store must opt in only when it can provide a real conditional commit.
    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace { .failed }

    /// Compatibility stores fail closed. A store must opt in only when it can provide a real conditional delete.
    func remove(replacing expected: String, for key: SecretKey) -> SecureRemove { .failed }
}

/// In-memory secure store — deterministic for tests and the local-only fallback
/// when iCloud Keychain is unavailable (shared/guest Apple TVs).
public final class InMemorySecureStore: SecureStore, @unchecked Sendable {
    private let storage = Mutex<[SecretKey: String]>([:])
    public let coordinationNamespace = "memory.\(UUID().uuidString)"

    public init(_ seed: [SecretKey: String] = [:]) {
        storage.withLock { $0 = seed }
    }

    public func string(for key: SecretKey) -> String? {
        storage.withLock { $0[key] }
    }

    @discardableResult
    public func set(_ value: String?, for key: SecretKey) -> Bool {
        storage.withLock {
            if let value { $0[key] = value } else { $0[key] = nil }
        }
        return true
    }

    public func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        storage.withLock { values in
            guard values[key] == nil else { return .present }
            values[key] = value
            return .inserted
        }
    }

    public func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        storage.withLock { values in
            if values[key] == value { return .alreadyPresent }
            guard values[key] == expected else { return .mismatch }
            values[key] = value
            return .replaced
        }
    }

    public func remove(replacing expected: String, for key: SecretKey) -> SecureRemove {
        storage.withLock { values in
            guard values[key] == expected else { return .mismatch }
            values[key] = nil
            return .removed
        }
    }

    public func removeAll() {
        storage.withLock { $0.removeAll() }
    }
}
