import DenKit
import Foundation

enum AccessCredentialMutation {
    enum Member: Sendable { case keep, set(String?), seed(String?) }
    enum Result: Equatable, Sendable {
        case saved(changedID: Bool, changedSecret: Bool)
        case readFailed
        case writeFailed
        case rollbackFailed
    }

    private static let lock = NSLock()

    /// Reads both legacy members while holding the same process lock as every tvOS writer. A caller receives a
    /// pair only when both reads succeeded and both members are non-empty; incomplete or unreadable state is not
    /// exposed member-by-member and therefore cannot be combined with another authority.
    static func completePair(in secure: any SecureStore) -> (id: String, secret: String)? {
        lock.withLock {
            guard case .some(.some(let id)) = snapshot(.cfAccessClientID, in: secure),
                  case .some(.some(let secret)) = snapshot(.cfAccessClientSecret, in: secure),
                  !id.isEmpty, !secret.isEmpty else { return nil }
            return (id, secret)
        }
    }

    /// Both legacy Keychain items have one snapshot/write/rollback authority. Every tvOS writer must use it so a
    /// foreground edit cannot interleave with an incoming household edit and manufacture a mixed token.
    static func apply(
        to secure: any SecureStore, id: Member, secret: Member
    ) -> Result {
        lock.withLock {
            guard let oldID = snapshot(.cfAccessClientID, in: secure),
                  let oldSecret = snapshot(.cfAccessClientSecret, in: secure) else { return .readFailed }
            let newID = value(id, keeping: oldID)
            let newSecret = value(secret, keeping: oldSecret)
            let changedID = newID != oldID
            let changedSecret = newSecret != oldSecret
            guard changedID || changedSecret else { return .saved(changedID: false, changedSecret: false) }
            guard !changedID || secure.set(newID, for: .cfAccessClientID) else { return .writeFailed }
            guard !changedSecret || secure.set(newSecret, for: .cfAccessClientSecret) else {
                return !changedID || secure.set(oldID, for: .cfAccessClientID) ? .writeFailed : .rollbackFailed
            }
            return .saved(changedID: changedID, changedSecret: changedSecret)
        }
    }

    private static func value(_ member: Member, keeping old: String?) -> String? {
        switch member {
        case .keep: old
        case .set(let value): value
        case .seed(let value): old ?? value
        }
    }

    private static func snapshot(_ key: SecretKey, in secure: any SecureStore) -> String?? {
        switch secure.read(key) {
        case .value(let value): .some(.some(value))
        case .missing: .some(nil)
        case .failed: nil
        }
    }
}

extension SettingsLogBridge {
    struct AppliedKeys {
        var changed = Set<String>()
        var durable = true
    }

    static let credentialPersistenceFailure = "credentials.persistenceFailed"
    static let credentialRollbackFailure = "credentials.rollbackFailed"
    static let credentialPersistenceNotice = String(localized:
        "Den couldn’t apply a credential changed on another device. Your previous credential is unchanged; try syncing again.")
    static let credentialRollbackNotice = String(localized:
        "Den couldn’t restore the previous Access token after Keychain refused an update. Open Advanced Settings and save the complete token again.")

    static func notice(for changedKeys: Set<String>) -> String? {
        if changedKeys.contains(credentialRollbackFailure) { return credentialRollbackNotice }
        if changedKeys.contains(credentialPersistenceFailure) { return credentialPersistenceNotice }
        if changedKeys.contains(pendingCeilingChange) { return pendingCeilingNotice }
        if changedKeys.contains(pendingPINChange) { return pendingPINNotice }
        return changeNotice(changedKeys)
    }

    /// Set or clear the allowed API keys. The Access members are one local transaction even for legacy writers
    /// that stamped them separately or changed only one member; a refusal applies both or neither.
    func applyKeys(_ keys: [String: ConfigValue?]) -> AppliedKeys {
        guard !Task.isCancelled else { return AppliedKeys(durable: false) }
        var result = AppliedKeys()
        applyAccess(keys, result: &result)
        for (name, value) in keys where name != "cfAccessId" && name != "cfAccessSecret" {
            if effectiveScope == .automaticHousehold, name == "simkl" { continue }
            guard let secret = Self.apiKeys[name] else { continue }
            if secret == .parentalPIN {
                let pin = applyPIN(value)
                if let marker = pin.changed { result.changed.insert(marker) }
                if !pin.durable { persistenceFailure(result: &result) }
                continue
            }
            apply(value, named: name, to: secret, result: &result)
        }
        return result
    }

    private func apply(
        _ value: ConfigValue?, named name: String, to secret: SecretKey, result: inout AppliedKeys
    ) {
        let saved: Bool
        switch value {
        case .string(let key)?: saved = secure.set(key, for: secret)
        case nil: saved = secure.set(nil, for: secret)
        default: return
        }
        if saved {
            result.changed.insert(name)
        } else {
            result.durable = false
            result.changed.insert(Self.credentialPersistenceFailure)
            DenLog.shared.error(.library, "library log: a credential change couldn't be written to Keychain")
        }
    }

    private func applyAccess(_ keys: [String: ConfigValue?], result: inout AppliedKeys) {
        let idInput = accessValue(keys["cfAccessId"])
        let secretInput = accessValue(keys["cfAccessSecret"])
        guard !idInput.isAbsent || !secretInput.isAbsent else { return }
        guard let id = idInput.member, let secret = secretInput.member else {
            persistenceFailure(result: &result)
            DenLog.shared.error(.library, "library log: an Access token member from another device isn't a string")
            return
        }
        switch AccessCredentialMutation.apply(to: secure, id: id, secret: secret) {
        case .saved(let changedID, let changedSecret):
            if changedID { result.changed.insert("cfAccessId") }
            if changedSecret { result.changed.insert("cfAccessSecret") }
        case .readFailed:
            persistenceFailure(result: &result)
            DenLog.shared.error(.library, "library log: the current Access token couldn't be read from Keychain")
        case .writeFailed: accessFailure(result: &result, rollbackFailed: false)
        case .rollbackFailed: accessFailure(result: &result, rollbackFailed: true)
        }
    }

    private enum AccessInput {
        case absent
        case member(AccessCredentialMutation.Member)
        case malformed

        var isAbsent: Bool {
            if case .absent = self { return true }
            return false
        }

        var member: AccessCredentialMutation.Member? {
            switch self {
            case .absent: .keep
            case .member(let member): member
            case .malformed: nil
            }
        }
    }

    private func accessValue(_ input: ConfigValue??) -> AccessInput {
        switch input {
        case .none: .absent
        case .some(.some(.string(let value))): .member(.set(value))
        case .some(nil): .member(.set(nil))
        default: .malformed
        }
    }

    private func persistenceFailure(result: inout AppliedKeys) {
        result.durable = false
        result.changed.insert(Self.credentialPersistenceFailure)
    }

    private func accessFailure(result: inout AppliedKeys, rollbackFailed: Bool) {
        result.durable = false
        result.changed.insert(rollbackFailed ? Self.credentialRollbackFailure : Self.credentialPersistenceFailure)
        DenLog.shared.error(.library, rollbackFailed
            ? "library log: an Access token rollback was refused by Keychain"
            : "library log: the Access token couldn't be written completely to Keychain")
    }
}
