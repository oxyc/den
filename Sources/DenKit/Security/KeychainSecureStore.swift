import CryptoKit
import Foundation
import Security

/// The Apple-platform `SecureStore`: generic-password Keychain items, iCloud-synchronized unless a key is
/// explicitly device-only. A failed read remains distinguishable from a missing item so callers never replace a
/// secret merely because the Keychain was temporarily unavailable.
public struct KeychainSecureStore: SecureStore {
    private static let tvService = DenBuildIdentity.tvKeychainService
    private static let retiredOwnerSplitService = "\(tvService).owner-split"
    /// Device-only transaction journals are written only by the containing app. Serialize every writer across all
    /// store/engine instances so the read precondition and Keychain commit form one process-wide linearization point.
    /// `read` may migrate a legacy item through `set`, so this lock must be recursive.
    private static let transactionLock = NSRecursiveLock()
    private let service: String
    public var coordinationNamespace: String { "keychain.\(service)" }

    public init(service: String = DenBuildIdentity.tvKeychainService) {
        self.service = service
    }

    private func baseQuery(_ key: SecretKey, synchronizable: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
            kSecAttrSynchronizable as String: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any,
        ]
    }

    private func baseQuery(_ key: SecretKey) -> [String: Any] {
        baseQuery(key, synchronizable: !key.isDeviceOnly)
    }

    public func string(for key: SecretKey) -> String? {
        guard case .value(let value) = read(key) else { return nil }
        return value
    }

    /// A device-only key written by an older build as synchronizable is migrated on its first successful read.
    public func read(_ key: SecretKey) -> SecureRead {
        let found = read(baseQuery(key), key)
        guard key.isDeviceOnly, found == .missing else { return found }
        let legacy = read(baseQuery(key, synchronizable: true), key)
        guard case .value(let value) = legacy else { return legacy }
        if set(value, for: key) {
            SecItemDelete(baseQuery(key, synchronizable: true) as CFDictionary)
            DenLog.shared.info(.auth, "moved \(key.rawValue) from iCloud Keychain to this device's")
        }
        return .value(value)
    }

    private func read(_ base: [String: Any], _ key: SecretKey) -> SecureRead {
        var query = base
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecItemNotFound:
            return .missing
        case errSecSuccess:
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                DenLog.shared.warning(.auth, "keychain item for \(key.rawValue) isn't readable text")
                return .failed
            }
            return .value(value)
        default:
            DenLog.shared.warning(.auth, "keychain read failed for \(key.rawValue): \(status)")
            return .failed
        }
    }

    @discardableResult
    public func set(_ value: String?, for key: SecretKey) -> Bool {
        Self.transactionLock.lock()
        defer { Self.transactionLock.unlock() }
        guard let value else {
            if key.isDeviceOnly {
                let legacyStatus = SecItemDelete(baseQuery(key, synchronizable: true) as CFDictionary)
                guard legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound else {
                    DenLog.shared.warning(
                        .auth, "legacy keychain delete failed for \(key.rawValue): \(legacyStatus)"
                    )
                    return false
                }
            }
            let status = SecItemDelete(baseQuery(key) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                DenLog.shared.warning(.auth, "keychain delete failed for \(key.rawValue): \(status)")
                return false
            }
            return true
        }
        let data = Data(value.utf8)
        var query = baseQuery(key)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrGeneric as String: Self.fingerprint(data),
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrGeneric as String] = Self.fingerprint(data)
            if key.isDeviceOnly {
                query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            let addStatus = SecItemAdd(query as CFDictionary, nil)
            if addStatus != errSecSuccess {
                DenLog.shared.warning(.auth, "keychain add failed for \(key.rawValue): \(addStatus)")
            }
            return addStatus == errSecSuccess
        }
        DenLog.shared.warning(.auth, "keychain update failed for \(key.rawValue): \(updateStatus)")
        return false
    }

    public func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        Self.transactionLock.lock()
        defer { Self.transactionLock.unlock() }
        // Reading first also migrates an older synchronizable copy of a now-device-only key. The add below remains
        // the commit point: a concurrent writer wins with `errSecDuplicateItem` and is never overwritten.
        switch read(key) {
        case .value: return .present
        case .failed: return .failed
        case .missing: break
        }
        var query = baseQuery(key)
        query[kSecValueData as String] = Data(value.utf8)
        query[kSecAttrGeneric as String] = Self.fingerprint(Data(value.utf8))
        if key.isDeviceOnly {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        switch SecItemAdd(query as CFDictionary, nil) {
        case errSecSuccess: return .inserted
        case errSecDuplicateItem: return .present
        case let status:
            DenLog.shared.warning(.auth, "keychain insert failed for \(key.rawValue): \(status)")
            return .failed
        }
    }

    public func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        Self.transactionLock.lock()
        defer { Self.transactionLock.unlock() }
        if value == expected { return read(key) == .value(value) ? .alreadyPresent : .mismatch }
        let expectedFingerprint = Self.fingerprint(Data(expected.utf8))
        let replacementData = Data(value.utf8)
        let replacementFingerprint = Self.fingerprint(replacementData)
        var query = baseQuery(key)
        query[kSecAttrGeneric as String] = expectedFingerprint
        let status = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: replacementData, kSecAttrGeneric as String: replacementFingerprint]
                as CFDictionary
        )
        if status == errSecSuccess { return .replaced }
        if status == errSecItemNotFound {
            switch read(key) {
            case .value(let current) where current == value: return .alreadyPresent
            case .value, .missing: return .mismatch
            case .failed: return .failed
            }
        }
        DenLog.shared.warning(.auth, "keychain conditional update failed for \(key.rawValue): \(status)")
        return .failed
    }

    public func remove(replacing expected: String, for key: SecretKey) -> SecureRemove {
        Self.transactionLock.lock()
        defer { Self.transactionLock.unlock() }
        var query = baseQuery(key)
        query[kSecAttrGeneric as String] = Self.fingerprint(Data(expected.utf8))
        switch SecItemDelete(query as CFDictionary) {
        case errSecSuccess: return .removed
        case errSecItemNotFound: return .mismatch
        case let status:
            DenLog.shared.warning(.auth, "keychain conditional delete failed for \(key.rawValue): \(status)")
            return .failed
        }
    }

    private static func fingerprint(_ value: Data) -> Data { Data(SHA256.hash(data: value)) }

    public func removeAll() {
        for key in SecretKey.allCases { set(nil, for: key) }
        // A pre-retirement tvOS build could leave these two classes behind. Keep reset semantics complete for the
        // supported upgrade window without ever enumerating or deleting the active service as a whole.
        if service == Self.tvService { _ = removeRetiredOwnerSplitSecrets() }
    }

    /// Deletes only the two retired Owner-split credential classes. The service guard is deliberate: this source is
    /// shared by Apple platforms, while iPhone/iPad use `<bundle id>.mobile` and never owned this tvOS migration.
    @discardableResult
    public func removeRetiredOwnerSplitSecrets() -> Bool {
        guard service == Self.tvService else { return false }
        return removeRetiredOwnerSplitSecrets(candidateService: Self.retiredOwnerSplitService) {
            SecItemDelete($0 as CFDictionary)
        }
    }

    @discardableResult
    func removeRetiredOwnerSplitSecrets(
        candidateService: String,
        delete: ([String: Any]) -> OSStatus
    ) -> Bool {
        Self.transactionLock.lock()
        defer { Self.transactionLock.unlock() }

        let journalAccount = "ownerSplitJournal"
        let queries: [[String: Any]] = [
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: journalAccount,
                kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            ],
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: journalAccount,
                kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
            ],
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: candidateService,
                kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            ],
        ]
        let statuses = queries.map(delete)
        let succeeded = statuses.allSatisfy { $0 == errSecSuccess || $0 == errSecItemNotFound }
        if !succeeded {
            // Do not include services, accounts, attempt references, or values in this diagnostic.
            DenLog.shared.warning(.auth, "retired Keychain cleanup failed; it will retry")
        }
        return succeeded
    }
}

/// Runs the retired tvOS cleanup once after a successful pass. `UserDefaults` stores only completion, never secret
/// material; a failed pass leaves it unset so a later foreground launch retries.
public enum RetiredOwnerSplitKeychainCleanup {
    static let completionKey = "den.retiredOwnerSplitKeychainCleanup.v1"

    @discardableResult
    public static func runIfNeeded(defaults: UserDefaults = .standard) -> Bool {
        runIfNeeded(defaults: defaults) { KeychainSecureStore().removeRetiredOwnerSplitSecrets() }
    }

    @discardableResult
    static func runIfNeeded(defaults: UserDefaults, cleanup: () -> Bool) -> Bool {
        if defaults.bool(forKey: completionKey) { return true }
        guard cleanup() else { return false }
        defaults.set(true, forKey: completionKey)
        return true
    }
}
