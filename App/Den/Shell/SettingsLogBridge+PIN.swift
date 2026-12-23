import DenKit

extension SettingsLogBridge {
    struct AppliedPIN {
        var changed: String?
        var durable = true
    }

    /// The PIN as it goes out: an in-flight Profiles hash first, then a held remote change, then the local PIN.
    func pinSetting() -> ConfigValue?? {
        switch secure.read(.profilesPINDeliveryPending) {
        case .value(let marker) where ParentalControls.isHash(marker): return .some(.string(marker))
        case .value, .failed: return nil
        case .missing: break
        }
        let held = secure.read(.pendingParentalPIN)
        if held != .missing {
            guard case .value(let value) = held else { return nil }
            return .some(value.isEmpty ? nil : .string(value))
        }
        ParentalControls.hashLegacyPIN(in: secure)
        switch secure.read(.parentalPIN) {
        case .missing, .value(""): return .some(nil)
        case .value(let pin) where ParentalControls.isHash(pin): return .some(.string(pin))
        default: return nil
        }
    }

    /// Apply an authenticated remote PIN without ever replacing an exact Profiles delivery in flight.
    func applyPIN(_ value: ConfigValue?) -> AppliedPIN {
        ParentalControls.withPINMutation { applyPINLocked(value) }
    }

    private func applyPINLocked(_ value: ConfigValue?) -> AppliedPIN {
        let sent: String?
        switch value {
        case nil: sent = nil
        case .string(let pin)? where ParentalControls.isStoredPIN(pin): sent = pin
        default:
            DenLog.shared.error(.library, "library log: the parental PIN from another device isn't one Den can check — ignored")
            return AppliedPIN()
        }
        let new = sent.map { ParentalControls.isHash($0) ? $0 : ParentalControls.hashPIN($0) }
        switch applyWhileProfilesPending(sent: sent, stored: new) {
        case .handled(let changed): return changed
        case .continueNormally: return applyPINNormally(sent: sent, stored: new)
        }
    }

    private enum PendingApply { case continueNormally, handled(AppliedPIN) }

    private func applyWhileProfilesPending(sent: String?, stored: String?) -> PendingApply {
        switch secure.read(.profilesPINDeliveryPending) {
        case .missing:
            return .continueNormally
        case .failed:
            DenLog.shared.error(.library, "library log: the Profiles PIN delivery marker couldn't be read — another device's change not applied")
            return .handled(AppliedPIN(durable: false))
        case .value(let marker):
            guard ParentalControls.isHash(marker) else {
                DenLog.shared.error(.library, "library log: the Profiles PIN delivery marker is invalid — another device's change not applied")
                return .handled(AppliedPIN())
            }
            let same = sent.map { ParentalControls.isHash($0) ? $0 == marker
                : ParentalControls.matches($0, stored: marker) }
            guard same != true else { return .handled(clearHeldPIN()) }
            guard keychainWrite(stored ?? "", for: .pendingParentalPIN) else {
                return .handled(AppliedPIN(durable: false))
            }
            DenLog.shared.notice(.library, "library log: another device changed the parental PIN — waiting for Profiles setup")
            return .handled(AppliedPIN(changed: Self.pendingPINChange))
        }
    }

    private func applyPINNormally(sent: String?, stored: String?) -> AppliedPIN {
        switch secure.read(.parentalPIN) {
        case .failed:
            DenLog.shared.error(.library, "library log: the parental PIN couldn't be read — another device's change not applied")
            return AppliedPIN(durable: false)
        case .missing, .value(""):
            guard let stored else { return clearHeldPIN() }
            guard keychainWrite(stored, for: .parentalPIN) else { return AppliedPIN(durable: false) }
            let cleared = clearHeldPIN()
            return AppliedPIN(changed: "parentalPIN", durable: cleared.durable)
        case .value(let current):
            let same = sent.map { ParentalControls.isHash($0) ? $0 == current
                : ParentalControls.matches($0, stored: current) }
            guard same != true else { return clearHeldPIN() }
            guard keychainWrite(stored ?? "", for: .pendingParentalPIN) else { return AppliedPIN(durable: false) }
            DenLog.shared.notice(.library, "library log: another device changed the parental PIN — waiting for the current PIN")
            return AppliedPIN(changed: Self.pendingPINChange)
        }
    }

    private func clearHeldPIN() -> AppliedPIN {
        switch secure.read(.pendingParentalPIN) {
        case .missing: return AppliedPIN()
        case .value:
            return AppliedPIN(durable: keychainWrite(nil, for: .pendingParentalPIN))
        case .failed:
            DenLog.shared.error(.library, "library log: the held parental PIN couldn't be read from the Keychain")
            return AppliedPIN(durable: false)
        }
    }

    private func keychainWrite(_ value: String?, for key: SecretKey) -> Bool {
        guard secure.set(value, for: key) else {
            DenLog.shared.error(.library, "library log: \(key.rawValue) couldn't be written to the Keychain")
            return false
        }
        return true
    }
}
