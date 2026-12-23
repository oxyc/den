import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// A Keychain whose writes can be made to fail.
private final class RefusingStore: SecureStore, @unchecked Sendable {
    var values: [SecretKey: String] = [:]
    var refusing = false
    func string(for key: SecretKey) -> String? { values[key] }
    func set(_ value: String?, for key: SecretKey) -> Bool {
        guard !refusing else { return false }
        values[key] = value
        return true
    }
    func removeAll() { values = [:] }
}

/// Allows the PIN write and refuses only the second pending-marker delete, with an optional rollback refusal.
private final class PendingClearRefusingStore: SecureStore, @unchecked Sendable {
    var values: [SecretKey: String]
    var refusesPendingClear = true
    var refusesRollback = false

    init(_ values: [SecretKey: String]) { self.values = values }
    func string(for key: SecretKey) -> String? { values[key] }
    func set(_ value: String?, for key: SecretKey) -> Bool {
        if key == .pendingParentalPIN, value == nil, refusesPendingClear { return false }
        values[key] = value
        return true
    }
    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        if key == .parentalPIN, refusesRollback { return .failed }
        if values[key] == value { return .alreadyPresent }
        guard values[key] == expected else { return .mismatch }
        values[key] = value
        return .replaced
    }
    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        if key == .parentalPIN, refusesRollback { return .failed }
        guard values[key] == nil else { return .present }
        values[key] = value
        return .inserted
    }
    func removeAll() { values = [:] }
}

/// CC-12 — proves the maturity ceiling is PIN-gated (it was changeable with no auth), and what it blocks.
/// A Keychain that can't read the PIN at all.
private final class UnreadablePINStore: SecureStore, @unchecked Sendable {
    func string(for key: SecretKey) -> String? { nil }
    func read(_ key: SecretKey) -> SecureRead { key == .parentalPIN ? .failed : .missing }
    func set(_ value: String?, for key: SecretKey) -> Bool { true }
    func removeAll() {}
}

@MainActor
@Suite("ParentalControls (CC-12)")
struct ParentalControlsTests {
    @Test("a Profiles PIN remains non-authoritative until its exact delivery is confirmed")
    func test_profilesPINDeliveryMarker() throws {
        let secure = InMemorySecureStore()
        let controls = ParentalControls(secure: secure,
                                        defaults: UserDefaults(suiteName: "parental-profiles-\(UUID())")!)

        let stored = try #require(controls.beginProfilesPINDelivery("1234"))
        #expect(controls.verify("1234"))
        #expect(!controls.hasAuthoritativeProfilesPIN)
        #expect(secure.read(.profilesPINDeliveryPending) == .value(stored))
        #expect(controls.beginProfilesPINDelivery("0000") == nil)
        #expect(controls.beginProfilesPINDelivery("1234") == stored)
        #expect(controls.pendingProfilesPINDelivery(matching: "0000") == nil)
        #expect(controls.pendingProfilesPINDelivery(matching: "1234") == stored)

        #expect(controls.finishProfilesPINDelivery(stored))
        #expect(controls.hasAuthoritativeProfilesPIN)
        #expect(secure.read(.profilesPINDeliveryPending) == .missing)
    }

    @Test("a crash after the delivery marker but before the PIN write safely resumes the same PIN")
    func test_profilesPINMarkerFirstCrash() throws {
        let secure = InMemorySecureStore()
        let stored = ParentalControls.hashPIN("1234", salt: Data(repeating: 4, count: 16))
        secure.set(stored, for: .profilesPINDeliveryPending)
        let controls = ParentalControls(secure: secure,
                                        defaults: UserDefaults(suiteName: "parental-profiles-\(UUID())")!)

        #expect(controls.beginProfilesPINDelivery("0000") == nil)
        #expect(secure.read(.parentalPIN) == .missing)
        #expect(try #require(controls.beginProfilesPINDelivery("1234")) == stored)
        #expect(secure.read(.parentalPIN) == .value(stored))
        #expect(!controls.hasAuthoritativeProfilesPIN)
    }

    @Test("a PIN change cannot orphan an in-flight Profiles delivery across a crash")
    func test_profilesPINPendingProhibitsChange() throws {
        let secure = InMemorySecureStore()
        let defaults = UserDefaults(suiteName: "parental-profiles-change-\(UUID())")!
        var controls = ParentalControls(secure: secure, defaults: defaults)
        let stored = try #require(controls.beginProfilesPINDelivery("1234"))

        #expect(!controls.changePIN(current: "1234", to: "5678"))
        #expect(controls.changePINResult(current: "1234", to: "5678") == .operationPending)
        #expect(secure.read(.parentalPIN) == .value(stored))
        #expect(secure.read(.profilesPINDeliveryPending) == .value(stored))

        // Reconstruct as after termination: the same explicit PIN can resume, while another PIN cannot replace it.
        controls = ParentalControls(secure: secure, defaults: defaults)
        #expect(controls.beginProfilesPINDelivery("5678") == nil)
        #expect(try #require(controls.beginProfilesPINDelivery("1234")) == stored)
        #expect(controls.pendingProfilesPINDelivery(matching: "1234") == stored)
        #expect(!controls.hasAuthoritativeProfilesPIN)
    }

    @Test("every direct PIN writer preserves a pending Profiles authority across reconstruction")
    func test_profilesPINPendingProhibitsSetAndAccept() throws {
        let secure = InMemorySecureStore()
        let defaults = UserDefaults(suiteName: "parental-profiles-writers-\(UUID())")!
        var controls = ParentalControls(secure: secure, defaults: defaults)
        let stored = try #require(controls.beginProfilesPINDelivery("1234"))
        let remote = ParentalControls.hashPIN("5678", salt: Data(repeating: 5, count: 16))
        secure.set(remote, for: .pendingParentalPIN)
        controls.reload()

        #expect(!controls.setPIN("9999"))
        #expect(!controls.acceptPINChange(current: "1234"))
        #expect(controls.setPINResult("9999") == .operationPending)
        #expect(controls.acceptPINChangeResult(current: "1234") == .operationPending)
        #expect(secure.read(.parentalPIN) == .value(stored))
        #expect(secure.read(.profilesPINDeliveryPending) == .value(stored))
        #expect(secure.read(.pendingParentalPIN) == .value(remote), "the remote change remains held")

        controls = ParentalControls(secure: secure, defaults: defaults)
        #expect(try #require(controls.beginProfilesPINDelivery("1234")) == stored)
        #expect(!controls.acceptPINChange(current: "1234"))
        #expect(secure.read(.pendingParentalPIN) == .value(remote))
    }

    private func controls(_ defaults: UserDefaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!,
                          secure: InMemorySecureStore = InMemorySecureStore()) -> ParentalControls {
        ParentalControls(secure: secure, defaults: defaults)
    }

    @Test("with a PIN set, raising the ceiling requires the correct PIN (AC1)")
    func test_parental_pinRequiredToUnlock() {
        let controls = controls()
        controls.setPIN("1234")
        #expect(controls.setCeiling("r", pin: "1234"))
        #expect(controls.ceiling == "r")
    }

    @Test("a wrong PIN keeps the restriction (AC2)")
    func test_parental_wrongPin() {
        let controls = controls()
        controls.setPIN("1234")
        #expect(!controls.setCeiling("r", pin: "9999"))
        #expect(controls.ceiling == nil)        // unchanged
        #expect(!controls.setCeiling("r", pin: nil))
        #expect(controls.ceiling == nil)
    }

    @Test("without a PIN, the ceiling changes freely (first-time setup)")
    func test_parental_noPin() {
        let controls = controls()
        #expect(controls.setCeiling("pg13", pin: nil))
        #expect(controls.ceiling == "pg13")
    }

    @Test("no limit is a removed key, and a stored \"none\" migrates to one")
    func test_parental_noneIsRemoved() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        defaults.set("none", forKey: ParentalControls.ceilingKey)
        let controls = controls(defaults)
        #expect(defaults.object(forKey: ParentalControls.ceilingKey) == nil)
        #expect(controls.ceiling == nil)

        controls.setCeiling("r", pin: nil)
        #expect(defaults.string(forKey: ParentalControls.ceilingKey) == "r")
        controls.setCeiling("none", pin: nil)
        #expect(defaults.object(forKey: ParentalControls.ceilingKey) == nil)
    }

    @Test("ratings map to levels by country, not by string")
    func test_parental_levels() {
        let cases: [(String, [String: Int])] = [
            ("US", ["G": 0, "PG": 0, "PG-13": 0, "R": 1, "NC-17": 2, "TV-Y": 0, "TV-Y7": 0, "TV-G": 0, "TV-PG": 0,
                    "TV-14": 0, "TV-MA": 1]),
            ("FI", ["S": 0, "K-7": 0, "K-12": 0, "T": 0, "7": 0, "12": 0, "K-16": 1, "K-18": 1, "16": 1, "18": 1]),
            ("SE", ["Btl": 0, "7": 0, "11": 0, "15": 1]),
            ("NO", ["A": 0, "6": 0, "9": 0, "12": 0, "15": 1, "18": 1]),
            ("DK", ["A": 0, "7": 0, "11": 0, "15": 1, "F": 1]),
            ("DE", ["0": 0, "6": 0, "12": 0, "16": 1, "18": 1]),
            ("GB", ["U": 0, "PG": 0, "12": 0, "12A": 0, "15": 1, "18": 1, "R18": 2]),
            ("FR", ["U": 0, "10": 0, "12": 0, "16": 1, "18": 1]),
            ("NL", ["AL": 0, "6": 0, "9": 0, "12": 0, "14": 0, "16": 1, "18": 1]),
            ("ES", ["APTA": 0, "A": 0, "7": 0, "12": 0, "16": 1, "18": 1, "X": 2]),
        ]
        for (country, ratings) in cases {
            for (rating, level) in ratings {
                #expect(ParentalControls.level(certification: rating, country: country) == level, "\(country) \(rating)")
            }
        }
        #expect(ParentalControls.level(certification: "PG", country: "US") == 0)
        #expect(ParentalControls.level(certification: "15", country: "US") == nil, "a GB rating means nothing in the US")
        #expect(ParentalControls.level(certification: "R", country: "FI") == nil)
        #expect(ParentalControls.level(certification: "NR", country: "US") == nil)
        #expect(ParentalControls.level(certification: "12", country: "IT") == nil, "an unmapped country is unknown")
    }

    @Test("a title's level is the stricter of the US and the region; unknown only when neither maps")
    func test_parental_levelFromCertifications() {
        #expect(ParentalControls.level(certifications: ["US": "PG-13", "FI": "K-16"], region: "FI") == 1)
        #expect(ParentalControls.level(certifications: ["US": "R", "FI": "K-12"], region: "fi") == 1)
        #expect(ParentalControls.level(certifications: ["FI": "K-16"], region: "FI") == 1, "no US rating")
        #expect(ParentalControls.level(certifications: ["US": "NC-17"], region: "FI") == 2, "no regional rating")
        #expect(ParentalControls.level(certifications: ["FI": "K-18"], region: "SE") == nil, "another country's rating")
        #expect(ParentalControls.level(certifications: ["US": "NR", "FI": "?"], region: "FI") == nil)
        #expect(ParentalControls.level(certifications: [:], region: nil) == nil)
    }

    @Test("no ceiling blocks nothing; PG-13 blocks level 1 and up; R blocks only level 2; unknown isn't blocked")
    func test_parental_isBlocked() {
        for certs in [["US": "PG-13"], ["US": "R"], ["US": "NC-17"], ["GB": "R18"]] {
            #expect(!ParentalControls.isBlocked(certifications: certs, region: "GB", ceiling: nil))
        }
        #expect(!ParentalControls.isBlocked(certifications: ["US": "TV-14"], region: nil, ceiling: "pg13"))
        #expect(ParentalControls.isBlocked(certifications: ["US": "TV-MA"], region: nil, ceiling: "pg13"))
        #expect(ParentalControls.isBlocked(certifications: ["FI": "K-16"], region: "FI", ceiling: "pg13"))
        #expect(!ParentalControls.isBlocked(certifications: ["FI": "K-16"], region: "FI", ceiling: "r"))
        #expect(ParentalControls.isBlocked(certifications: ["ES": "X"], region: "ES", ceiling: "r"))
        #expect(ParentalControls.isBlocked(certifications: ["US": "PG-13", "GB": "R18"], region: "GB", ceiling: "r"))
        #expect(!ParentalControls.isBlocked(certifications: ["IT": "VM18"], region: "IT", ceiling: "pg13"))
    }

    @Test("another device's PIN change is taken only with the current PIN, or dropped to keep this TV's")
    func test_parental_pendingPINChange() {
        let secure = InMemorySecureStore([.parentalPIN: "1234", .pendingParentalPIN: "5678"])
        let controls = controls(secure: secure)
        #expect(controls.pinChangeWaiting)
        #expect(!controls.acceptPINChange(current: "0000"))
        #expect(controls.acceptPINChangeResult(current: "0000") == .incorrectPIN)
        #expect(controls.verify("1234") && controls.pinChangeWaiting)
        #expect(controls.acceptPINChange(current: "1234"))
        #expect(controls.verify("5678") && !controls.pinChangeWaiting)

        secure.set("", for: .pendingParentalPIN)
        controls.reload()
        controls.dropPINChange()
        #expect(controls.verify("5678") && !controls.pinChangeWaiting, "keeping the PIN leaves it as it was")

        secure.set("", for: .pendingParentalPIN)
        controls.reload()
        #expect(controls.acceptPINChange(current: "5678"))
        #expect(!controls.hasPIN, "an accepted clear removes the PIN")
    }

    @Test("the PIN is stored as sha256:<salt>:<SHA-256(salt ‖ PIN)> and checked by recomputing it")
    func test_parental_pinIsSaltedHash() throws {
        let secure = InMemorySecureStore()
        let controls = controls(secure: secure)
        #expect(controls.setPIN("1234"))
        let stored = try #require(secure.string(for: .parentalPIN))
        let parts = stored.split(separator: ":").map(String.init)
        #expect(parts.count == 3 && parts[0] == "sha256")
        let salt = try #require(Data(base64Encoded: parts[1]))
        #expect(salt.count == 16)
        #expect(parts[2] == Data(SHA256.hash(data: salt + Data("1234".utf8))).base64EncodedString())
        #expect(controls.verify("1234") && !controls.verify("1235"))
        #expect(ParentalControls.hashPIN("1234") != ParentalControls.hashPIN("1234"), "a fresh salt each time")

        let zeroSalt = Data(count: 16)
        #expect(ParentalControls.hashPIN("0000", salt: zeroSalt)
                == "sha256:\(zeroSalt.base64EncodedString()):\(Data(SHA256.hash(data: zeroSalt + Data("0000".utf8))).base64EncodedString())")
    }

    @Test("a PIN is exactly four digits, here as from the log; a legacy plain PIN still checks and is hashed when changed")
    func test_parental_pinFormat() {
        for pin in ["123", "12345", "abcd", "12 4", "١٢٣٤", ""] {
            #expect(!ParentalControls.isValidPIN(pin), "\(pin)")
        }
        #expect(ParentalControls.isStoredPIN("1234") && ParentalControls.isStoredPIN(ParentalControls.hashPIN("9999")))
        #expect(!ParentalControls.isStoredPIN("sha256:bad:bad") && !ParentalControls.isStoredPIN("hunter2"))

        let secure = InMemorySecureStore([.parentalPIN: "1234"])
        let controls = controls(secure: secure)
        #expect(!controls.setPIN("12"), "too short")
        #expect(controls.setPINResult("12") == .invalidPIN)
        #expect(controls.setPINResult("9999") == .stateChanged)
        #expect(controls.verify("1234"), "an older build's plain PIN still checks")
        #expect(!controls.changePIN(current: "1234", to: "99999"), "the new one must be four digits")
        #expect(controls.changePIN(current: "1234", to: "5678"))
        #expect(secure.string(for: .parentalPIN)?.hasPrefix("sha256:") == true, "rewritten as a hash")
    }

    @Test("a plain PIN an older build stored, of any length, is rewritten as its hash at launch and still checks")
    func test_parental_legacyPlainPINHashed() {
        for legacy in ["1234", "123456"] {
            let secure = InMemorySecureStore([.parentalPIN: legacy])
            let controls = controls(secure: secure)
            let stored = secure.string(for: .parentalPIN) ?? ""
            #expect(ParentalControls.isHash(stored), "\(legacy)")
            #expect(controls.hasPIN && controls.verify(legacy) && !controls.verify("0000"), "\(legacy)")
        }

        let refusing = RefusingStore()
        refusing.values = [.parentalPIN: "123456"]
        refusing.refusing = true
        let controls = ParentalControls(secure: refusing, defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        #expect(refusing.values[.parentalPIN] == "123456", "a refused rewrite leaves it as it was")
        #expect(controls.verify("123456"), "and it still checks here")
    }

    @Test("a PIN that can't be read locks the limit: nothing verifies or changes the ceiling")
    func test_parental_unreadablePINLocks() {
        let controls = ParentalControls(secure: UnreadablePINStore(),
                                        defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        #expect(controls.hasPIN, "an unreadable PIN counts as set")
        #expect(!controls.verify("1234") && !controls.verify(""))
        #expect(!controls.setCeiling(nil, pin: nil) && !controls.setCeiling(nil, pin: "1234"))
        #expect(!controls.changePIN(current: "1234", to: "5678"))
        #expect(controls.changePINResult(current: "1234", to: "5678") == .secureStorageUnavailable)
    }

    @Test("a PIN write the Keychain refuses reports failure and leaves a waiting change in place")
    func test_parental_refusedKeychainWrite() {
        let store = RefusingStore()
        store.values = [.parentalPIN: ParentalControls.hashPIN("1234"), .pendingParentalPIN: ParentalControls.hashPIN("5678")]
        let controls = ParentalControls(secure: store, defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        store.refusing = true
        #expect(!controls.changePIN(current: "1234", to: "4321"))
        #expect(!controls.acceptPINChange(current: "1234"))
        #expect(controls.changePINResult(current: "1234", to: "4321") == .secureStorageUnavailable)
        #expect(controls.acceptPINChangeResult(current: "1234") == .secureStorageUnavailable)
        #expect(controls.dropPINChangeResult() == .secureStorageUnavailable)
        #expect(controls.pinChangeWaiting && controls.verify("1234"))

        let empty = RefusingStore()
        empty.refusing = true
        let unset = ParentalControls(
            secure: empty, defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        )
        #expect(unset.setPINResult("1234") == .secureStorageUnavailable)
    }

    @Test("a second-write refusal preserves a retryable PIN change or reports the committed partial state")
    func test_parental_pendingClearFailureReconcilesPIN() {
        let old = ParentalControls.hashPIN("1234")
        let remote = ParentalControls.hashPIN("5678")
        let store = PendingClearRefusingStore([.parentalPIN: old, .pendingParentalPIN: remote])
        let controls = ParentalControls(
            secure: store, defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        )

        #expect(controls.changePINResult(current: "1234", to: "4321") == .secureStorageUnavailable)
        #expect(store.values[.parentalPIN] == old)
        #expect(store.values[.pendingParentalPIN] == remote,
                "a refused local change must not discard the held remote change")

        #expect(controls.acceptPINChangeResult(current: "1234") == .secureStorageUnavailable)
        #expect(store.values[.parentalPIN] == old)
        #expect(store.values[.pendingParentalPIN] == remote,
                "a rollback keeps the exact old credential and the held change retryable")

        store.refusesRollback = true
        #expect(controls.acceptPINChangeResult(current: "1234") == .changedPendingCleanup)
        #expect(controls.verify("5678"))
        #expect(store.values[.pendingParentalPIN] == remote,
                "the typed partial result retains the marker until the visible Keep recovery succeeds")

        store.refusesPendingClear = false
        #expect(controls.dropPINChangeResult() == .changed)
        #expect(!controls.pinChangeWaiting && controls.verify("5678"))
    }

    @Test("every PIN write schedules a sync")
    func test_parental_pinWritesSync() {
        let secure = InMemorySecureStore()
        let controls = controls(secure: secure)
        final class Count { var n = 0 }
        let count = Count()
        controls.onChange = { count.n += 1 }
        controls.setPIN("1234")
        _ = controls.changePIN(current: "1234", to: "5678")
        secure.set(ParentalControls.hashPIN("9999"), for: .pendingParentalPIN)
        controls.reload()
        controls.dropPINChange()
        _ = controls.acceptPINChange(current: "5678")   // nothing waits: refused, no sync
        #expect(count.n == 3)
    }

    @Test("a looser limit held from another device takes the PIN to accept, or is dropped to keep this TV's")
    func test_parental_heldCeiling() {
        let defaults = UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!
        let controls = controls(defaults)
        controls.setPIN("1234")
        controls.setCeiling("pg13", pin: "1234")
        defaults.set("none", forKey: ParentalControls.heldCeilingKey)
        controls.reload()
        #expect(controls.heldCeiling == "none")
        #expect(!controls.acceptCeilingChange(pin: "0000"))
        #expect(controls.ceiling == "pg13")
        #expect(controls.acceptCeilingChange(pin: "1234"))
        #expect(controls.ceiling == nil && controls.heldCeiling == nil)

        defaults.set("r", forKey: ParentalControls.heldCeilingKey)
        controls.reload()
        controls.dropCeilingChange()
        #expect(controls.ceiling == nil && controls.heldCeiling == nil)

        defaults.set("r", forKey: ParentalControls.heldCeilingKey)
        controls.setCeiling("pg13", pin: "1234")
        #expect(controls.heldCeiling == nil, "a change made here supersedes the held one")
    }

    @Test("with a limit set, a title whose ratings can't be read is blocked; with none, nothing is asked")
    func test_parental_blocksWhenRatingsFail() async {
        struct Offline: Error {}
        final class Asked { var calls = 0 }
        let asked = Asked()
        let failing: () async throws -> [String: String] = { asked.calls += 1; throw Offline() }
        let controls = controls()
        let id = MediaIdentifier(550, .movie)

        #expect(!(await controls.blocks(id, region: nil, ratings: failing)), "no limit: not blocked")
        #expect(asked.calls < 1, "and the ratings aren't looked up")

        controls.setCeiling("pg13", pin: nil)
        #expect(await controls.blocks(id, region: nil, ratings: failing), "ratings that can't be read block")
        #expect(await controls.blocks(id, region: "FI") { ["FI": "K-16"] })
        #expect(!(await controls.blocks(id, region: nil) { ["US": "PG"] }))
        #expect(!(await controls.blocks(id, region: nil) { ["US": "NR"] }), "read but unmapped stays unknown")
    }

    @Test("the billboard autoplays a trailer only when the parental limit lets the title through")
    func test_parental_billboardAutoplay() async {
        struct Offline: Error {}
        let id = MediaIdentifier(550, .movie)
        #expect(!(await FeaturedHero.mayAutoplay(id) { _ in true }))
        #expect(await FeaturedHero.mayAutoplay(id) { _ in false })

        let controls = controls()
        #expect(await FeaturedHero.mayAutoplay(id) { await controls.blocks($0, region: nil) { throw Offline() } },
                "no limit: the trailer plays without a lookup")
        controls.setCeiling("pg13", pin: nil)
        #expect(!(await FeaturedHero.mayAutoplay(id) { await controls.blocks($0, region: nil) { ["US": "R"] } }))
        #expect(!(await FeaturedHero.mayAutoplay(id) { await controls.blocks($0, region: nil) { throw Offline() } }),
                "a title that couldn't be checked under a limit doesn't preview")
        #expect(await FeaturedHero.mayAutoplay(id) { await controls.blocks($0, region: nil) { ["US": "PG"] } })
    }

    @Test("changing or clearing the PIN needs the current one")
    func test_parental_changePIN() {
        let controls = controls()
        controls.setPIN("1234")
        #expect(!controls.changePIN(current: "0000", to: "5678"))
        #expect(controls.verify("1234"))
        #expect(controls.changePIN(current: "1234", to: "5678"))
        #expect(controls.verify("5678") && !controls.verify("1234"))
        #expect(controls.changePIN(current: "5678", to: ""))
        #expect(!controls.hasPIN)
    }

    @Test("the PIN can be changed but not cleared, locally or from another device, while a restricted profile exists")
    func test_parental_pinSurvivesWhileRestrictedProfileExists() {
        let secure = InMemorySecureStore([.parentalPIN: ParentalControls.hashPIN("1234")])
        let controls = controls(secure: secure)
        controls.restrictedProfileExists = { true }

        #expect(!controls.changePIN(current: "1234", to: ""), "Kid to Owner must keep needing a PIN")
        #expect(controls.changePINResult(current: "1234", to: "") == .restrictedProfile)
        #expect(controls.hasPIN && controls.verify("1234"))
        #expect(controls.changePIN(current: "1234", to: "5678"), "a new PIN is still allowed")

        secure.set("", for: .pendingParentalPIN)
        controls.reload()
        #expect(!controls.acceptPINChange(current: "5678"), "another device's removal is refused too")
        #expect(controls.acceptPINChangeResult(current: "5678") == .restrictedProfile)
        #expect(controls.hasPIN)

        controls.restrictedProfileExists = { false }
        #expect(controls.acceptPINChange(current: "5678"))
        #expect(!controls.hasPIN)
    }
}
