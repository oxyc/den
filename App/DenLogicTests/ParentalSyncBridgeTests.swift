import DenKit
import Foundation
import Testing
@testable import Den

/// The parental limit and PIN as the settings bridge hands them to the record log, and how it takes another
/// device's change: a stricter limit at once, a looser one or a PIN change held for the PIN, published as held.
@MainActor
@Suite("Parental settings in the record log")
struct ParentalSyncBridgeTests {
    private final class Keychain: SecureStore, @unchecked Sendable {
        var values: [SecretKey: String] = [:]
        var refusingWrites: Set<SecretKey> = []
        var failedReads: Set<SecretKey> = []
        func string(for key: SecretKey) -> String? { values[key] }
        func read(_ key: SecretKey) -> SecureRead {
            if failedReads.contains(key) { return .failed }
            return values[key].map(SecureRead.value) ?? .missing
        }
        func set(_ value: String?, for key: SecretKey) -> Bool {
            guard !refusingWrites.contains(key) else { return false }
            values[key] = value
            return true
        }
        func removeAll() { values = [:] }
    }

    private final class Box: @unchecked Sendable { var changed: Set<String> = [] }

    private func bridge(_ defaults: UserDefaults, _ keychain: Keychain, _ box: Box) -> SettingsLogBridge {
        SettingsLogBridge(defaults: defaults, secure: keychain) { box.changed = $0 }
    }

    @Test("the parental limit travels as pg13/r or null, and the PIN as a key")
    func test_parentalLimitAndPIN() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let keychain = Keychain()
        defaults.set("pg13", forKey: "den.maturityCeiling")
        let box = Box()
        let bridge = bridge(defaults, keychain, box)
        var settings = await bridge.settings()
        #expect(settings["prefs"]?["den.maturityCeiling"] == .some(.string("pg13")), "the TV publishes its ceiling")
        #expect(settings["keys"]?["parentalPIN"] == .some(nil))

        defaults.set("none", forKey: "den.maturityCeiling")
        settings = await bridge.settings()
        #expect(settings["prefs"]?["den.maturityCeiling"] == .some(nil), "an old \"none\" goes out as no limit")

        await bridge.apply(["prefs": ["den.maturityCeiling": .string("r")], "keys": ["parentalPIN": .string("9876")]])
        #expect(defaults.string(forKey: "den.maturityCeiling") == "r", "a stricter limit from the log applies")
        let stored = keychain.values[.parentalPIN] ?? ""
        #expect(ParentalControls.isHash(stored) && ParentalControls.matches("9876", stored: stored),
                "an older client's plain PIN is taken, kept as its hash")
        #expect(box.changed == ["parentalPIN"])
        #expect(await bridge.settings()["keys"]?["parentalPIN"] == .some(.string(stored)), "and goes out as the hash")
        await bridge.apply(["prefs": ["den.maturityCeiling": .string("nc17")]])
        #expect(defaults.string(forKey: "den.maturityCeiling") == "r", "a ceiling Den doesn't know is ignored")
        await bridge.apply(["prefs": ["den.maturityCeiling": .int(1)]])
        #expect(defaults.string(forKey: "den.maturityCeiling") == "r", "a type mismatch is ignored")
        keychain.values[.parentalPIN] = nil   // with a PIN, a looser limit would wait for it
        await bridge.apply(["prefs": ["den.maturityCeiling": nil]])
        #expect(defaults.object(forKey: "den.maturityCeiling") == nil)
        #expect(SettingsLogBridge.changeNotice(["parentalPIN"]) == "Another of your devices changed your parental PIN.")
    }

    @Test("a PIN from the log never replaces or clears this TV's PIN: it waits, published as the held value")
    func test_pinChangeWaitsForCurrentPIN() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let keychain = Keychain()
        let mine = ParentalControls.hashPIN("1234"), theirs = ParentalControls.hashPIN("9876")
        keychain.values[.parentalPIN] = mine
        let box = Box()
        let bridge = bridge(defaults, keychain, box)

        await bridge.apply(["keys": ["parentalPIN": .string("not a pin")]])
        #expect(keychain.values[.pendingParentalPIN] == nil, "a value that isn't a PIN is ignored")

        await bridge.apply(["keys": ["parentalPIN": .string(theirs)]])
        #expect(keychain.values[.parentalPIN] == mine)
        #expect(keychain.values[.pendingParentalPIN] == theirs)
        #expect(box.changed == [SettingsLogBridge.pendingPINChange])
        #expect(await bridge.settings()["keys"]?["parentalPIN"] == .some(.string(theirs)), "the held value goes out")

        await bridge.apply(["keys": ["parentalPIN": nil]])
        #expect(keychain.values[.parentalPIN] == mine, "a clear waits too")
        #expect(keychain.values[.pendingParentalPIN] == "")
        #expect(await bridge.settings()["keys"]?["parentalPIN"] == .some(nil))

        await bridge.apply(["keys": ["parentalPIN": .string(mine)]])
        #expect(keychain.values[.pendingParentalPIN] == nil, "a later value equal to this TV's PIN drops the held one")

        keychain.refusingWrites = [.pendingParentalPIN]
        box.changed = []
        await bridge.apply(["keys": ["parentalPIN": .string(theirs)]])
        #expect(box.changed == [SettingsLogBridge.credentialPersistenceFailure]
                    && keychain.values[.pendingParentalPIN] == nil,
                "a change the Keychain wouldn't hold isn't reported as held, but as not applied")
    }

    @Test("PIN read, direct write, and held write refusal leave the incoming apply incomplete")
    func test_pinPersistenceRefusalIsNotAcknowledged() async {
        let remote = ParentalControls.hashPIN("9876")

        let unreadable = Keychain()
        unreadable.failedReads = [.parentalPIN]
        let unreadableBridge = bridge(
            UserDefaults(suiteName: "settings-pin-read-refusal-\(UUID())")!, unreadable, Box()
        )
        #expect(!(await unreadableBridge.applyDurably(["keys": ["parentalPIN": .string(remote)]], stamps: [:])))

        let direct = Keychain()
        direct.refusingWrites = [.parentalPIN]
        let directBridge = bridge(UserDefaults(suiteName: "settings-pin-write-refusal-\(UUID())")!, direct, Box())
        #expect(!(await directBridge.applyDurably(["keys": ["parentalPIN": .string(remote)]], stamps: [:])))
        #expect(direct.values[.parentalPIN] == nil)

        let held = Keychain()
        held.values[.parentalPIN] = ParentalControls.hashPIN("1234")
        held.refusingWrites = [.pendingParentalPIN]
        let heldBridge = bridge(UserDefaults(suiteName: "settings-pin-held-refusal-\(UUID())")!, held, Box())
        #expect(!(await heldBridge.applyDurably(["keys": ["parentalPIN": .string(remote)]], stamps: [:])))
        #expect(held.values[.pendingParentalPIN] == nil)
    }

    @Test("a remote PIN in the marker-first crash window is held behind the exact Profiles authority")
    func test_profilesMarkerHoldsRemotePINBeforeParentWrite() async throws {
        let defaults = UserDefaults(suiteName: "settings-log-profiles-marker-\(UUID())")!
        let keychain = Keychain()
        let marker = ParentalControls.hashPIN("1234", salt: Data(repeating: 6, count: 16))
        let remote = ParentalControls.hashPIN("5678", salt: Data(repeating: 7, count: 16))
        keychain.values[.profilesPINDeliveryPending] = marker
        let box = Box()
        let bridge = bridge(defaults, keychain, box)

        await bridge.apply(["keys": ["parentalPIN": .string(remote)]])
        #expect(keychain.read(.parentalPIN) == .missing, "the remote value cannot fill the marker-first gap")
        #expect(keychain.read(.profilesPINDeliveryPending) == .value(marker))
        #expect(keychain.read(.pendingParentalPIN) == .value(remote), "the remote change remains available later")
        #expect(box.changed == [SettingsLogBridge.pendingPINChange])
        #expect(await bridge.settings()["keys"]?["parentalPIN"] == .some(.string(marker)),
                "sync continues publishing the exact local in-flight authority")

        // Reconstruct after the crash and resume the same call-entered PIN. Restoring the second write must not
        // erase the remote change which arrived between marker and parentalPIN.
        let controls = ParentalControls(secure: keychain, defaults: defaults)
        #expect(try #require(controls.beginProfilesPINDelivery("1234")) == marker)
        #expect(keychain.read(.parentalPIN) == .value(marker))
        #expect(keychain.read(.pendingParentalPIN) == .value(remote))
        #expect(!controls.acceptPINChange(current: "1234"))
    }

    @Test("a freshly applied remote PIN beats a stale no-PIN UI projection")
    func test_remotePINCannotBeOverwrittenBeforeControlsReload() async {
        let defaults = UserDefaults(suiteName: "settings-log-stale-parental-projection-\(UUID())")!
        let keychain = Keychain()
        let controls = ParentalControls(secure: keychain, defaults: defaults)
        #expect(!controls.hasPIN, "the UI projection begins without a PIN")
        let remote = ParentalControls.hashPIN("5678", salt: Data(repeating: 8, count: 16))
        let bridge = bridge(defaults, keychain, Box())

        await bridge.apply(["keys": ["parentalPIN": .string(remote)]])
        #expect(!controls.hasPIN, "the deterministic interleaving is before the UI callback reloads")
        #expect(!controls.setPIN("1234"))
        #expect(controls.beginProfilesPINDelivery("1234") == nil)
        #expect(keychain.read(.parentalPIN) == .value(remote))
        #expect(keychain.read(.profilesPINDeliveryPending) == .missing,
                "a remote PIN requires the normal current-PIN path, never a Profiles marker")

        controls.reload()
        #expect(controls.hasPIN && controls.verify("5678"))
    }

    @Test("a plain PIN an older build stored is published only as its hash, and not at all if the hash can't be stored")
    func test_legacyPlainPINNeverPublishedRaw() async {
        for legacy in ["1234", "123456"] {
            let keychain = Keychain()
            keychain.values[.parentalPIN] = legacy
            let bridge = bridge(UserDefaults(suiteName: "settings-log-\(UUID())")!, keychain, Box())
            let published = await bridge.settings()["keys"]?["parentalPIN"]
            let stored = keychain.values[.parentalPIN] ?? ""
            #expect(ParentalControls.isHash(stored) && ParentalControls.matches(legacy, stored: stored), "\(legacy)")
            #expect(published == .some(.string(stored)), "\(legacy): the hash goes out, never the plain PIN")

            if legacy.count == 4 {
                await bridge.apply(["keys": ["parentalPIN": .string(legacy)]])
                #expect(keychain.values[.pendingParentalPIN] == nil, "the same PIN sent plain is no change")
            }
        }

        let refusing = Keychain()
        refusing.values[.parentalPIN] = "123456"
        refusing.refusingWrites = [.parentalPIN]
        let bridge = bridge(UserDefaults(suiteName: "settings-log-\(UUID())")!, refusing, Box())
        let keys = await bridge.settings()["keys"] ?? [:]
        #expect(!keys.keys.contains("parentalPIN"), "a PIN that stays plain is left out, not published raw")
    }

    @Test("a stricter limit from the log applies at once; a looser one or none waits for the PIN, published as held")
    func test_ceilingChangeWaitsForPIN() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let keychain = Keychain()
        keychain.values[.parentalPIN] = ParentalControls.hashPIN("1234")
        defaults.set("r", forKey: "den.maturityCeiling")
        let box = Box()
        let bridge = bridge(defaults, keychain, box)

        await bridge.apply(["prefs": ["den.maturityCeiling": .string("pg13")]])
        #expect(defaults.string(forKey: "den.maturityCeiling") == "pg13", "stricter applies at once")
        #expect(box.changed.isEmpty)

        await bridge.apply(["prefs": ["den.maturityCeiling": nil]])
        #expect(defaults.string(forKey: "den.maturityCeiling") == "pg13", "no limit waits")
        #expect(defaults.string(forKey: ParentalControls.heldCeilingKey) == "none")
        #expect(box.changed == [SettingsLogBridge.pendingCeilingChange])
        #expect(await bridge.settings()["prefs"]?["den.maturityCeiling"] == .some(nil), "the held value goes out")

        await bridge.apply(["prefs": ["den.maturityCeiling": .string("r")]])
        #expect(defaults.string(forKey: ParentalControls.heldCeilingKey) == "r", "a newer looser one replaces it")
        #expect(await bridge.settings()["prefs"]?["den.maturityCeiling"] == .some(.string("r")))

        await bridge.apply(["prefs": ["den.maturityCeiling": .string("pg13")]])
        #expect(defaults.object(forKey: ParentalControls.heldCeilingKey) == nil, "equal to this TV's drops the held one")
        #expect(await bridge.settings()["prefs"]?["den.maturityCeiling"] == .some(.string("pg13")))

        keychain.values[.parentalPIN] = nil
        await bridge.apply(["prefs": ["den.maturityCeiling": nil]])
        #expect(defaults.object(forKey: "den.maturityCeiling") == nil, "without a PIN a looser limit applies directly")
    }
}
