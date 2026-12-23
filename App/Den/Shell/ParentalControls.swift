import DenKit
import Foundation
import Observation

/// PIN-gated maturity ceiling (CC-12). Once a PIN is set, changing the ceiling requires it. The PIN lives in the Keychain (CC-07) as a salted hash; both it and the ceiling travel in the
/// library log (den-spec library-v2 §3: `prefs.den.maturityCeiling`, `keys.parentalPIN`).
@MainActor
@Observable
final class ParentalControls {
    enum PINMutationResult: Equatable {
        case changed
        case invalidPIN
        case incorrectPIN
        case restrictedProfile
        case operationPending
        case stateChanged
        case secureStorageUnavailable
        case changedPendingCleanup
        case noPendingChange
    }

    private nonisolated static let pinMutationLock = NSLock()

    /// The settings bridge is not main-actor isolated. Serialize its Keychain PIN writes with every UI writer so
    /// the marker-first protocol cannot be interleaved between checking the marker and replacing `parentalPIN`.
    nonisolated static func withPINMutation<T>(_ body: () -> T) -> T { pinMutationLock.withLock(body) }

    /// The choices Settings offers, least to most permissive. "none" is the UI's name for no limit, which is
    /// stored as a removed key (the wire's `null`).
    static let choices: [String] = ["none", "pg13", "r"]
    /// The ceilings that can be stored, as the wire spells them.
    nonisolated static let storedCeilings: Set<String> = ["pg13", "r"]
    nonisolated static let ceilingKey = "den.maturityCeiling"
    /// A looser ceiling another device set, held until the PIN is entered on this TV: "pg13", "r", or "none" for
    /// no limit.
    nonisolated static let heldCeilingKey = "den.maturityCeiling.held"

    private let secure: any SecureStore
    private let defaults: UserDefaults
    private let diagnostics: DenLog
    /// Schedules a library sync after a change: the Keychain, unlike UserDefaults, doesn't announce one.
    var onChange: (() -> Void)?
    var onPolicyChange: (() -> Void)?
    /// True while a live restricted profile exists. The PIN is what returns a Kid to Owner, so it can be changed to
    /// another PIN but never cleared then, whether the request is local or a held change from another device.
    var restrictedProfileExists: () -> Bool = { false }

    /// The stored ceiling; nil is no limit.
    private(set) var ceiling: String?
    private(set) var hasPIN = false
    /// Another device changed or cleared the PIN; it waits for this TV's current PIN (`acceptPINChange`).
    private(set) var pinChangeWaiting = false
    /// A looser ceiling another device set, waiting for the PIN (`acceptCeilingChange`); "none" is no limit.
    private(set) var heldCeiling: String?

    init(secure: any SecureStore = AppSecrets.secureStore, defaults: UserDefaults = .standard,
         diagnostics: DenLog = .shared) {
        self.secure = secure
        self.defaults = defaults
        self.diagnostics = diagnostics
        // Builds before the ceiling synced stored "none" for no limit; the wire has no such value.
        if defaults.string(forKey: Self.ceilingKey) == "none" { defaults.removeObject(forKey: Self.ceilingKey) }
        Self.hashLegacyPIN(in: secure)
        reload()
    }

    /// Re-read the ceiling and the PIN state: after the library log applied another device's change.
    func reload() {
        let previous = ceiling
        let previousPIN = hasPIN
        ceiling = defaults.string(forKey: Self.ceilingKey).flatMap { Self.storedCeilings.contains($0) ? $0 : nil }
        switch secure.read(.parentalPIN) {
        case .value(let pin): hasPIN = !pin.isEmpty
        case .missing: hasPIN = false
        // A PIN that can't be read counts as set: the limit stays locked rather than open.
        case .failed: hasPIN = true
        }
        if previous != ceiling || previousPIN != hasPIN { onPolicyChange?() }
        pinChangeWaiting = secure.read(.pendingParentalPIN) != .missing
        heldCeiling = defaults.string(forKey: Self.heldCeilingKey).flatMap { Self.isHeldCeiling($0) ? $0 : nil }
    }

    // MARK: - The PIN

    /// A PIN is exactly four digits.
    nonisolated static func isValidPIN(_ pin: String) -> Bool {
        ParentalPINCredential.isValidPIN(pin)
    }

    /// The PIN as stored and synced: `sha256:<base64 16-byte salt>:<base64 SHA-256(salt ‖ UTF-8 PIN)>`.
    nonisolated static func hashPIN(_ pin: String, salt: Data? = nil) -> String {
        ParentalPINCredential.hashPIN(pin, salt: salt)
    }

    /// Whether a stored or synced PIN is one Den can check: the salted hash, or an older client's plain four digits.
    nonisolated static func isStoredPIN(_ value: String) -> Bool {
        ParentalPINCredential.isStoredPIN(value)
    }

    /// Whether `pin` is the one `stored` holds, by recomputing its hash. A plain stored PIN (from an older build or
    /// client) compares directly.
    nonisolated static func matches(_ pin: String, stored: String) -> Bool {
        ParentalPINCredential.matches(pin, stored: stored)
    }

    /// Whether a stored or synced PIN is the salted hash, not a plain PIN.
    nonisolated static func isHash(_ value: String) -> Bool { ParentalPINCredential.isHash(value) }

    /// Builds before the PIN synced stored it plain, and not always four digits. Store its hash instead, so it is
    /// never published raw and still checks here. Logged either way; a refused write leaves it plain, and the
    /// settings bridge then leaves the PIN out of what it publishes.
    nonisolated static func hashLegacyPIN(in secure: any SecureStore) {
        withPINMutation { hashLegacyPINLocked(in: secure) }
    }

    private nonisolated static func hashLegacyPINLocked(in secure: any SecureStore) {
        // A Profiles setup marker is the exact hash its one-shot authorization must deliver. Even a semantic
        // rewrite of the PIN is forbidden until that receipt settles, because a crash must resume the same bytes.
        guard secure.read(.profilesPINDeliveryPending) == .missing else { return }
        guard case .value(let stored) = secure.read(.parentalPIN), !stored.isEmpty, !isHash(stored) else { return }
        if secure.set(hashPIN(stored), for: .parentalPIN) {
            DenLog.shared.notice(.app, "parental PIN: a plain PIN from an older build is now stored as its hash")
        } else {
            DenLog.shared.error(.app, "parental PIN: a plain PIN from an older build couldn't be rewritten as its hash")
        }
    }

    /// Set a PIN where there was none. False when it isn't four digits or the Keychain refused it.
    @discardableResult
    func setPIN(_ pin: String) -> Bool {
        setPINResult(pin) == .changed
    }

    func setPINResult(_ pin: String) -> PINMutationResult {
        Self.withPINMutation {
            guard Self.isValidPIN(pin) else { return .invalidPIN }
            switch secure.read(.profilesPINDeliveryPending) {
            case .value: return .operationPending
            case .failed: return .secureStorageUnavailable
            case .missing: break
            }
            switch secure.read(.parentalPIN) {
            case .value(""), .missing: break
            case .value: return .stateChanged
            case .failed: return .secureStorageUnavailable
            }
            switch secure.read(.pendingParentalPIN) {
            case .value: return .stateChanged
            case .failed: return .secureStorageUnavailable
            case .missing: break
            }
            guard write(Self.hashPIN(pin), for: .parentalPIN, "the new PIN") else {
                return .secureStorageUnavailable
            }
            clearPendingPIN()
            changed()
            return .changed
        }
    }

    /// Begin the Profiles one-action flow with a durable marker written before the PIN itself. Until the exact
    /// stamped row is confirmed at den-edge and `finishProfilesPINDelivery` clears this marker, the PIN is local
    /// only and must not authorize a migration. A retry reuses the same hash only for the same call-entered PIN.
    func beginProfilesPINDelivery(_ pin: String) -> String? {
        Self.withPINMutation { beginProfilesPINDeliveryLocked(pin) }
    }

    private func beginProfilesPINDeliveryLocked(_ pin: String) -> String? {
        switch secure.read(.profilesPINDeliveryPending) {
        case .value(let pending):
            return resumeProfilesPINDelivery(pending, pin: pin)
        case .failed:
            return nil
        case .missing:
            guard storedPINIsAbsent, secure.read(.pendingParentalPIN) == .missing,
                  Self.isValidPIN(pin) else { return nil }
            let stored = Self.hashPIN(pin)
            guard write(stored, for: .profilesPINDeliveryPending, "the Profiles PIN delivery marker") else {
                return nil
            }
            guard write(stored, for: .parentalPIN, "the new PIN") else {
                _ = secure.set(nil, for: .profilesPINDeliveryPending)
                return nil
            }
            changed()
            return stored
        }
    }

    private func resumeProfilesPINDelivery(_ pending: String, pin: String) -> String? {
        guard Self.isHash(pending), Self.matches(pin, stored: pending) else { return nil }
        switch secure.read(.parentalPIN) {
        case .value(let stored) where stored == pending:
            return pending
        case .missing:
            guard write(pending, for: .parentalPIN, "the new PIN") else { return nil }
            changed()
            return pending
        case .value, .failed:
            return nil
        }
    }

    func pendingProfilesPINDelivery(matching pin: String) -> String? {
        guard case .value(let pending) = secure.read(.profilesPINDeliveryPending),
              Self.isHash(pending), Self.matches(pin, stored: pending),
              secure.read(.parentalPIN) == .value(pending) else { return nil }
        return pending
    }

    /// Clear the local-only marker only after the caller has authenticated an exact value-and-clock receipt.
    func finishProfilesPINDelivery(_ stored: String) -> Bool {
        Self.withPINMutation {
            guard secure.read(.profilesPINDeliveryPending) == .value(stored),
                  secure.read(.parentalPIN) == .value(stored),
                  secure.set(nil, for: .profilesPINDeliveryPending),
                  secure.read(.profilesPINDeliveryPending) == .missing else { return false }
            reload()
            return true
        }
    }

    /// Failed or unreadable delivery state fails closed: a merely local PIN is not an authoritative configured PIN.
    var hasAuthoritativeProfilesPIN: Bool {
        secure.read(.profilesPINDeliveryPending) == .missing && hasPIN
    }

    /// Replace the PIN, or clear it with an empty `new`. The current PIN is required. A PIN change made here
    /// supersedes one waiting from another device.
    func changePIN(current: String, to new: String) -> Bool {
        changePINResult(current: current, to: new) == .changed
    }

    func changePINResult(current: String, to new: String) -> PINMutationResult {
        // Profiles setup binds its one explicit action to the exact hash in this marker. Changing that hash while
        // delivery is pending would leave the action unable to resume after a crash. Finish its authoritative
        // delivery before changing it; no plaintext is retained to rebind it safely.
        Self.withPINMutation {
            guard new.isEmpty || Self.isValidPIN(new) else { return .invalidPIN }
            guard !(new.isEmpty && restrictedProfileExists()) else { return .restrictedProfile }
            switch secure.read(.profilesPINDeliveryPending) {
            case .value: return .operationPending
            case .failed: return .secureStorageUnavailable
            case .missing: break
            }
            let stored: String
            switch verifyForMutation(current) {
            case .accepted(let value): stored = value
            case .incorrect: return .incorrectPIN
            case .unavailable: return .secureStorageUnavailable
            }
            let replacement = new.isEmpty ? nil : Self.hashPIN(new)
            guard write(replacement, for: .parentalPIN, "the changed PIN") else {
                return .secureStorageUnavailable
            }
            guard clearPendingPIN() else {
                if restorePIN(stored, replacing: replacement) {
                    reload()
                    return .secureStorageUnavailable
                }
                changed()
                return .changedPendingCleanup
            }
            changed()
            return .changed
        }
    }

    /// Take the PIN another device set, once the current PIN is entered. The change keeps waiting if it can't be
    /// read or written.
    func acceptPINChange(current: String) -> Bool {
        acceptPINChangeResult(current: current) == .changed
    }

    func acceptPINChangeResult(current: String) -> PINMutationResult {
        // The held remote change remains available after Profiles setup settles; applying it now would orphan the
        // exact local hash which a crash must be able to resume.
        Self.withPINMutation {
            switch secure.read(.profilesPINDeliveryPending) {
            case .value: return .operationPending
            case .failed: return .secureStorageUnavailable
            case .missing: break
            }
            let stored: String
            switch verifyForMutation(current) {
            case .accepted(let value): stored = value
            case .incorrect: return .incorrectPIN
            case .unavailable: return .secureStorageUnavailable
            }
            let pending: String
            switch secure.read(.pendingParentalPIN) {
            case .value(let value): pending = value
            case .missing: return .noPendingChange
            case .failed:
                DenLog.shared.error(.app, "parental PIN: the waiting change couldn't be read from the Keychain")
                return .secureStorageUnavailable
            }
            guard !(pending.isEmpty && restrictedProfileExists()) else {
                DenLog.shared.notice(.app, "parental PIN: another device's removal refused — a restricted profile exists")
                return .restrictedProfile
            }
            guard pending.isEmpty || Self.isStoredPIN(pending) else { return .stateChanged }
            let replacement: String? = pending.isEmpty ? nil : pending
            guard write(replacement, for: .parentalPIN, "the accepted PIN") else {
                return .secureStorageUnavailable
            }
            guard clearPendingPIN() else {
                if restorePIN(stored, replacing: replacement) {
                    reload()
                    return .secureStorageUnavailable
                }
                changed()
                return .changedPendingCleanup
            }
            changed()
            return .changed
        }
    }

    /// Keep this TV's PIN: it goes out to the library again on the next sync.
    @discardableResult
    func dropPINChange() -> Bool {
        dropPINChangeResult() == .changed
    }

    func dropPINChangeResult() -> PINMutationResult {
        Self.withPINMutation {
            switch secure.read(.profilesPINDeliveryPending) {
            case .value: return .operationPending
            case .failed: return .secureStorageUnavailable
            case .missing: break
            }
            switch secure.read(.pendingParentalPIN) {
            case .missing: return .noPendingChange
            case .failed: return .secureStorageUnavailable
            case .value: break
            }
            guard clearPendingPIN() else { return .secureStorageUnavailable }
            changed()
            return .changed
        }
    }

    /// Whether `pin` opens the limit: anything does when no PIN is set, nothing does when the PIN can't be read.
    func verify(_ pin: String) -> Bool {
        switch secure.read(.parentalPIN) {
        case .missing, .value(""): return true
        case .value(let stored): return Self.matches(pin, stored: stored)
        case .failed:
            DenLog.shared.error(.app, "parental PIN: couldn't be read from the Keychain — treated as locked")
            return false
        }
    }

    private enum PINVerification { case accepted(String), incorrect, unavailable }

    private func verifyForMutation(_ pin: String) -> PINVerification {
        switch secure.read(.parentalPIN) {
        case .missing, .value(""): return .incorrect
        case .value(let stored): return Self.matches(pin, stored: stored) ? .accepted(stored) : .incorrect
        case .failed:
            DenLog.shared.error(.app, "parental PIN: couldn't be read from the Keychain — treated as locked")
            return .unavailable
        }
    }

    @discardableResult
    private func clearPendingPIN() -> Bool {
        switch secure.read(.pendingParentalPIN) {
        case .missing: return true
        case .failed: return false
        case .value: return write(nil, for: .pendingParentalPIN, "the cleared PIN change")
        }
    }

    /// A PIN write and the device-only pending marker are distinct Keychain items. If the second write fails,
    /// restore the exact previous PIN with a compare-and-swap so retry still uses the PIN the screen authenticated.
    /// A concurrent replacement is never overwritten; that rare partial outcome is surfaced distinctly instead.
    private func restorePIN(_ previous: String, replacing applied: String?) -> Bool {
        let restored: Bool
        if let applied {
            switch secure.replace(previous, replacing: applied, for: .parentalPIN) {
            case .replaced, .alreadyPresent: restored = secure.read(.parentalPIN) == .value(previous)
            case .mismatch, .failed: restored = false
            }
        } else {
            switch secure.insertIfMissing(previous, for: .parentalPIN) {
            case .inserted: restored = true
            case .present: restored = secure.read(.parentalPIN) == .value(previous)
            case .failed: restored = false
            }
        }
        if !restored {
            DenLog.shared.error(.app, "parental PIN: the waiting change couldn't be cleared or rolled back")
        }
        return restored
    }

    private func write(_ value: String?, for key: SecretKey, _ what: String) -> Bool {
        guard secure.set(value, for: key) else {
            DenLog.shared.error(.app, "parental PIN: \(what) couldn't be written to the Keychain")
            return false
        }
        return true
    }

    /// Read inside `pinMutationLock`: the observable `hasPIN` projection may lag an authenticated log apply.
    /// Older builds could leave an empty Keychain value for a cleared PIN, which has always meant no PIN.
    private var storedPINIsAbsent: Bool {
        switch secure.read(.parentalPIN) {
        case .missing, .value(""): true
        case .value, .failed: false
        }
    }

    private func changed() {
        reload()
        onChange?()
    }

    // MARK: - The ceiling

    /// How strict a ceiling is: PG-13 is strictest, then R, then no limit.
    nonisolated static func strictness(_ ceiling: String?) -> Int {
        switch ceiling {
        case "pg13": 0
        case "r": 1
        default: 2
        }
    }

    nonisolated static func isHeldCeiling(_ value: String) -> Bool {
        value == "none" || storedCeilings.contains(value)
    }

    /// Change the ceiling ("none" or nil for no limit). When a PIN is set it is required (and must be
    /// correct). A change made here supersedes one held from another device. Returns whether it was allowed.
    @discardableResult
    func setCeiling(_ value: String?, pin: String?) -> Bool {
        if hasPIN {
            guard let pin, verify(pin) else { return false }
        }
        store(ceiling: value)
        defaults.removeObject(forKey: Self.heldCeilingKey)
        changed()
        return true
    }

    /// Take the looser ceiling another device set, once the PIN is entered.
    func acceptCeilingChange(pin: String) -> Bool {
        guard let held = heldCeiling, verify(pin) else { return false }
        store(ceiling: held)
        defaults.removeObject(forKey: Self.heldCeilingKey)
        changed()
        return true
    }

    /// Keep this TV's ceiling: it goes out to the library again on the next sync.
    func dropCeilingChange() {
        defaults.removeObject(forKey: Self.heldCeilingKey)
        changed()
    }

    private func store(ceiling value: String?) {
        if let value, Self.storedCeilings.contains(value) {
            defaults.set(value, forKey: Self.ceilingKey)
        } else {
            defaults.removeObject(forKey: Self.ceilingKey)
        }
    }

    /// A rating's level in its country's system (`ParentalRatings`); nil when that country or rating isn't mapped.
    nonisolated static func level(certification: String?, country: String) -> Int? {
        ParentalRatings.level(certification: certification, country: country)
    }

    /// A title's level: the stricter of its US rating and its rating in `region`. nil only when neither maps.
    nonisolated static func level(certifications: [String: String], region: String?) -> Int? {
        ParentalRatings.level(certifications: certifications, region: region)
    }

    /// Whether `ceiling` blocks a title with these ratings. No ceiling blocks nothing, and neither does a title
    /// whose level is unknown.
    nonisolated static func isBlocked(certifications: [String: String], region: String?, ceiling: String?) -> Bool {
        ParentalRatings.isBlocked(certifications: certifications, region: region, ceiling: ceiling)
    }

    /// Whether a play of this title needs its ratings looked up: a ceiling is set.
    func needsCheck(_ id: MediaIdentifier) -> Bool {
        ceiling != nil
    }

    /// Whether the limit stops a play or preview of this title now. `ratings` is only asked when a ceiling is set.
    /// Ratings that can't be read block the title: with a limit set, a title Den couldn't check is not let through.
    /// A title whose ratings were read but don't map is still unknown, and not blocked.
    func blocks(_ id: MediaIdentifier, region: String?, ratings: () async throws -> [String: String]) async -> Bool {
        guard needsCheck(id) else { return false }
        do {
            return isBlocked(id, certifications: try await ratings(), region: region)
        } catch {
            diagnostics.error(.player, "profile content policy: ratings_unavailable outcome=blocked")
            return true
        }
    }

    /// Whether this title is blocked now: over the ceiling.
    func isBlocked(_ id: MediaIdentifier, certifications: [String: String], region: String?) -> Bool {
        Self.isBlocked(certifications: certifications, region: region, ceiling: ceiling)
    }

    /// Close Kid Settings opened with the Owner PIN. A profile switch ends that grant, so it never carries into the
    /// next profile's session.
    func relockSettings() {
        settingsAuthorityGeneration &+= 1
        settingsUnlocked = false
    }

    /// Whether the Owner PIN has opened a Kid's Settings for this viewing session. It ends with the next profile
    /// change (`relockSettings`), so Settings are asked for again every time the Kid is entered.
    private(set) var settingsUnlocked = false
    /// Changes whenever the Owner-PIN Settings grant is opened or retired. A durable operation may account for
    /// the one retirement caused by its own profile reconciliation without treating a later grant as equivalent.
    private(set) var settingsAuthorityGeneration: UInt64 = 0

    /// Open a Kid's Settings with the Owner PIN (the one that returns a Kid to Owner); false when it is wrong.
    func unlockSettings(pin: String) -> Bool {
        guard hasPIN else { return true }
        guard verify(pin) else { return false }
        if !settingsUnlocked { settingsAuthorityGeneration &+= 1 }
        settingsUnlocked = true
        return true
    }
}
