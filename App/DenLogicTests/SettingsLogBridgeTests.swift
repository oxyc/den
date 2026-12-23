import CryptoKit
import DenKit
import Foundation
import Testing
@testable import Den

/// The TV's settings as the record log's settings rows see them, and remote changes written back.
@MainActor
@Suite("Settings in the record log (P2)")
struct SettingsLogBridgeTests {
    @Test("profile topology gives the household no preferences and a profile every profile preference")
    func profileSettingsOwnershipPartition() async {
        let householdDefaults = UserDefaults(suiteName: "settings-household-\(UUID())")!
        let profileDefaults = UserDefaults(suiteName: "settings-profile-\(UUID())")!
        let secure = InMemorySecureStore()
        let household = SettingsLogBridge(defaults: householdDefaults, secure: secure,
                                          scope: .automaticHousehold) { _ in }
        let profile = SettingsLogBridge(defaults: profileDefaults, secure: secure, scope: .profile) { _ in }

        #expect((await household.settings())["prefs"]?.count == UserPreferences.syncedDefaultsTypes.count,
                "before topology the default-off household keeps legacy behavior")
        await household.observeProfileDirectory(.invalid)
        let householdSettings = await household.settings()
        let profileSettings = await profile.settings()
        #expect(Set(householdSettings["prefs"]?.keys.map { $0 } ?? []) == SettingsLogBridge.householdPreferences)
        #expect(Set(profileSettings["prefs"]?.keys.map { $0 } ?? []) == SettingsLogBridge.profilePreferences)
        #expect(householdSettings["prefs"]?.isEmpty == true, "region and services are the profile's too")
        #expect(householdSettings["keys"]?["simkl"] == nil)
        // follows-v1 and addon-state-v1: a profile's follows, update marks and addon state are its own, never the
        // household's.
        #expect(Set(profileSettings.keys) == ["prefs", Follows.followsRow, Follows.updatesRow, AddonContentState.rowName])
        #expect(householdSettings[Follows.followsRow] == nil && householdSettings[Follows.updatesRow] == nil)

        householdDefaults.set("fi", forKey: "den.watchRegion")
        householdDefaults.set(true, forKey: "den.hideAnime")
        await household.apply(["prefs": ["den.watchRegion": .string("US"), "den.hideAnime": .bool(false)]])
        #expect(householdDefaults.string(forKey: "den.watchRegion") == "fi", "household ignores every preference")
        #expect(householdDefaults.bool(forKey: "den.hideAnime"))

        profileDefaults.set("fi", forKey: "den.watchRegion")
        profileDefaults.set(true, forKey: "den.hideAnime")
        await profile.apply(["prefs": ["den.watchRegion": .string("US"), "den.hideAnime": .bool(false)]])
        #expect(profileDefaults.string(forKey: "den.watchRegion") == "US", "the profile takes its own region")
        #expect(!profileDefaults.bool(forKey: "den.hideAnime"))
    }

    @Test("a profile's follows and marks reach the log and come back from another device")
    func profileFollowsRoundTrip() async {
        let defaults = UserDefaults(suiteName: "settings-profile-follows-\(UUID())")!
        let bridge = SettingsLogBridge(defaults: defaults, secure: InMemorySecureStore(), scope: .profile) { _ in }
        let preferences = UserPreferences(defaults: defaults)
        preferences.setFollow("tv:1399", true)
        preferences.markUpdates(["episode:tv:1399:8:5"], .read)
        let published = await bridge.settings()
        #expect(published[Follows.followsRow]?["tv:1399"].map { $0 != nil } == true)
        #expect(published[Follows.updatesRow]?["episode:tv:1399:8:5"] == .some(.string("read")))

        await bridge.apply([Follows.followsRow: ["person:525": .int(1_794_312_000_000), "tv:1399": nil],
                            Follows.updatesRow: ["release:movie:550": .string("dismissed")]])
        preferences.reload()
        #expect(preferences.follows == ["person:525": 1_794_312_000_000])
        #expect(preferences.updateMarks["release:movie:550"] == .dismissed)
    }

    @Test("profile settings reject values outside the shared schema")
    func profileSettingsValidateValues() async {
        let defaults = UserDefaults(suiteName: "settings-profile-values-\(UUID())")!
        defaults.set(3, forKey: "den.maxSubtitlesPerLanguage")
        defaults.set("US", forKey: "den.watchRegion")
        let bridge = SettingsLogBridge(defaults: defaults, secure: InMemorySecureStore(), scope: .profile) { _ in }

        await bridge.apply(["prefs": [
            "den.maxSubtitlesPerLanguage": .int(101),
            "den.watchRegion": .string("us"),
            "den.preferredAudioLanguage": .string("EN"),
        ]])

        #expect(defaults.integer(forKey: "den.maxSubtitlesPerLanguage") == 3)
        #expect(defaults.string(forKey: "den.watchRegion") == "US")
        #expect(defaults.object(forKey: "den.preferredAudioLanguage") == nil)
    }

    private final class Keychain: SecureStore, @unchecked Sendable {
        var values: [SecretKey: String] = [:]
        var failing: Set<SecretKey> = []
        var refusingWrites: Set<SecretKey> = []
        func string(for key: SecretKey) -> String? { values[key] }
        func read(_ key: SecretKey) -> SecureRead {
            if failing.contains(key) { return .failed }
            return values[key].map { .value($0) } ?? .missing
        }
        func set(_ value: String?, for key: SecretKey) -> Bool {
            guard !refusingWrites.contains(key) else { return false }
            values[key] = value
            return true
        }
        func removeAll() { values = [:] }
    }

    private func bridge(_ defaults: UserDefaults, _ keychain: Keychain,
                        applied: @escaping @MainActor @Sendable (Set<String>) -> Void = { _ in }) -> SettingsLogBridge {
        SettingsLogBridge(defaults: defaults, secure: keychain, onApplied: applied)
    }

    @Test("reports every synced preference, unset ones as nil, and the API keys it can read")
    func test_reportsManagedSettings() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        defaults.set(true, forKey: "den.hideWatched")
        defaults.set([16, 99], forKey: "den.excludedGenreIDs")
        let keychain = Keychain()
        keychain.values[.tmdbAPIKey] = "TMDB1"
        keychain.failing = [.omdbAPIKey]

        let settings = await bridge(defaults, keychain).settings()
        let prefs = settings["prefs"] ?? [:]
        #expect(prefs["den.hideWatched"] == .some(.bool(true)))
        #expect(prefs["den.excludedGenreIDs"] == .some(.intArray([16, 99])))
        #expect(prefs.keys.contains("den.minReleaseYear") && prefs["den.minReleaseYear"] == .some(nil))
        #expect(prefs["den.deviceID"] == nil, "only synced preferences")
        let keys = settings["keys"] ?? [:]
        #expect(keys["tmdb"] == .some(.string("TMDB1")))
        #expect(keys["doesthedogdie"] == .some(nil))
        #expect(keys.keys.contains("simkl"), "SIMKL's token travels")
        #expect(!keys.keys.contains("omdb"), "a key that couldn't be read isn't managed, so it can't look cleared")
    }

    @Test("writes a remote change back whitelisted and type-checked, and says which API keys changed")
    func test_appliesChanges() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        defaults.set(1990, forKey: "den.minReleaseYear")
        let keychain = Keychain()
        final class Box: @unchecked Sendable { var changed: Set<String> = [] }
        let box = Box()

        await bridge(defaults, keychain) { box.changed = $0 }.apply([
            "prefs": ["den.hideAnime": .bool(true), "den.minReleaseYear": nil,
                      "den.hideWatched": .int(1), "den.somethingElse": .bool(true)],
            "keys": ["tmdb": .string("NEW"), "simkl": .string("SIMKL1"), "unknown": .string("nope")],
        ])
        #expect(defaults.bool(forKey: "den.hideAnime"))
        #expect(defaults.object(forKey: "den.minReleaseYear") == nil, "a cleared setting clears")
        #expect(defaults.object(forKey: "den.hideWatched") == nil, "a type mismatch is dropped")
        #expect(defaults.object(forKey: "den.somethingElse") == nil, "only whitelisted preferences")
        #expect(keychain.values[.tmdbAPIKey] == "NEW")
        #expect(keychain.values[.simklAccessToken] == "SIMKL1")
        #expect(box.changed == ["tmdb", "simkl"], "a key outside the whitelist is never taken from the log")
    }

    @Test("subtitle deltas apply as one validated pair and malformed partial writes roll back")
    func test_subtitlePreferenceIsAtomic() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let bridge = bridge(defaults, Keychain())
        let preferred = SubtitlePreferenceContract.preferredLanguageKey
        let explicit = SubtitlePreferenceContract.explicitPreferenceKey

        await bridge.apply(["prefs": [preferred: .string("sv"), explicit: .bool(true)]])
        #expect(defaults.string(forKey: preferred) == "sv")
        #expect(defaults.bool(forKey: explicit))

        for malformed: [String: ConfigValue?] in [
            [explicit: .bool(false)],
            [explicit: .bool(true)],
            [preferred: nil, explicit: .bool(false)],
        ] {
            await bridge.apply(["prefs": malformed])
            #expect(defaults.string(forKey: preferred) == "sv")
            #expect(defaults.bool(forKey: explicit), "neither half of a malformed pair may apply")
        }

        let first = WireStamp(t: 1, c: 0, d: "web1")
        let second = WireStamp(t: 2, c: 0, d: "web1")
        await bridge.apply(
            ["prefs": [preferred: nil, explicit: .bool(true)]],
            stamps: ["prefs": [preferred: first, explicit: second]]
        )
        #expect(defaults.string(forKey: preferred) == "sv")
        #expect(defaults.bool(forKey: explicit), "members from separate writes cannot form one choice")

        await bridge.apply(["prefs": [preferred: nil]])
        #expect(defaults.string(forKey: preferred) == nil)
        #expect(defaults.bool(forKey: explicit), "a stale preferred-only tombstone is explicit Off")
    }
}

extension SettingsLogBridgeTests {
    private static func signingKey() -> String {
        Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
    }

    @Test("reports each pinned signing key, and one unpinned since as removed")
    func test_reportsTrust() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let trust = TrustedKeyStore(defaults: defaults)
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), trust: trust) { _ in }
        let url = URL(string: "https://atlas.example/manifest.json")!
        #expect(await bridge.settings()["trust"] == [:])

        let key = Self.signingKey()
        trust.pin("ed25519:\(key)", for: url)
        #expect(await bridge.settings()["trust"] == [url.absoluteString: .string(key)], "plain base64 on the wire")
        trust.unpin(url)
        #expect(await bridge.settings()["trust"] == [url.absoluteString: nil], "an unpin goes out as null")
    }

    @Test("a key pinned elsewhere is applied with pin's check; a bad key or a mismatch is ignored; a burst of unpins isn't")
    func test_appliesTrust() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let trust = TrustedKeyStore(defaults: defaults)
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), trust: trust) { _ in }
        let urls = (0..<7).map { URL(string: "https://addon\($0).example/manifest.json")! }
        let key = Self.signingKey()

        await bridge.apply(["trust": [urls[0].absoluteString: .string(key), urls[1].absoluteString: .string("not-a-key"),
                                      urls[2].absoluteString: .bool(true)]])
        #expect(trust.pins == [urls[0].absoluteString: key], "a URL this TV never had is pinned")

        await bridge.apply(["trust": [urls[0].absoluteString: nil]])
        #expect(trust.pins.isEmpty, "null unpins")

        urls.forEach { trust.pin(key, for: $0) }
        let burst = Dictionary(uniqueKeysWithValues: urls.dropFirst().map { ($0.absoluteString, ConfigValue?.none) })
        await bridge.apply(["trust": burst])
        #expect(trust.pins.count == 7, "six unpins at once is over the cap")
    }

    private static let tvID = "aaaaaaaaaaaaaaaa"

    private func devicesDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        defaults.set(Self.tvID, forKey: "den.deviceID")
        return defaults
    }

    @Test("an unpin goes out as removed from the pins' own defaults, whatever defaults the bridge has")
    func test_trustReportedWithThePins() async {
        let trustDefaults = UserDefaults(suiteName: "settings-log-trust-\(UUID())")!
        let trust = TrustedKeyStore(defaults: trustDefaults)
        let url = URL(string: "https://atlas.example/manifest.json")!
        trust.pin(Self.signingKey(), for: url)
        let first = SettingsLogBridge(defaults: UserDefaults(suiteName: "settings-log-\(UUID())")!, secure: Keychain(),
                                      trust: trust) { _ in }
        _ = await first.settings()
        #expect(trust.reported == [url.absoluteString])

        trust.unpin(url)
        let second = SettingsLogBridge(defaults: UserDefaults(suiteName: "settings-log-\(UUID())")!, secure: Keychain(),
                                       trust: TrustedKeyStore(defaults: trustDefaults)) { _ in }
        #expect(await second.settings()["trust"] == [url.absoluteString: nil])
    }

    @Test("unpins are capped per write: one write unpinning six is refused, six writes unpinning one each apply")
    func test_trustCapPerWrite() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let trust = TrustedKeyStore(defaults: defaults)
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), trust: trust) { _ in }
        let urls = (0..<6).map { "https://addon\($0).example/manifest.json" }
        let key = Self.signingKey()
        urls.forEach { trust.pin(key, for: URL(string: $0)!) }
        let unpins = Dictionary(uniqueKeysWithValues: urls.map { ($0, ConfigValue?.none) })

        let oneWrite = WireStamp(t: 1_789_000_000_000, c: 0, d: "web1")
        await bridge.apply(["trust": unpins], stamps: ["trust": Dictionary(uniqueKeysWithValues: urls.map { ($0, oneWrite) })])
        #expect(trust.pins.count == 6, "six unpins in one write is over the cap")

        let separate = Dictionary(uniqueKeysWithValues: urls.enumerated().map { index, url in
            (url, WireStamp(t: 1_789_000_000_000 + Int64(index) * 86_400_000, c: 0, d: "web1"))
        })
        await bridge.apply(["trust": unpins], stamps: ["trust": separate])
        #expect(trust.pins.isEmpty, "a week of single unpins all apply")
    }

    @Test("this TV lists itself as an Apple TV under its device id, rewriting seen at most once a day")
    func test_devicesListSelf() async {
        let defaults = devicesDefaults()
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_789_000_000) }
        let clock = Clock()
        let devices = LibraryDevices(defaults: defaults, now: { clock.now })
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), devices: devices) { _ in }
        let ms = 1_789_000_000_000
        #expect(await bridge.settings()["devices"] == ["\(Self.tvID).name": .string("Apple TV"),
                                                       "\(Self.tvID).kind": .string("tv"),
                                                       "\(Self.tvID).seen": .int(ms),
                                                       "\(Self.tvID).format": .int(4),
                                                       "\(Self.tvID).control": .int(2)])
        clock.now = clock.now.addingTimeInterval(23 * 3600)
        #expect(await bridge.settings()["devices"]?["\(Self.tvID).seen"] == .some(.int(ms)), "not rewritten within a day")
        clock.now = clock.now.addingTimeInterval(2 * 3600)
        #expect(await bridge.settings()["devices"]?["\(Self.tvID).seen"] == .some(.int(ms + 25 * 3600 * 1000)))
        #expect(devices.devices.first?.id == Self.tvID)
    }

    @Test("this TV publishes the addons waiting for its approval, sorted, and clears the entry once none wait")
    func test_devicesPending() async {
        let defaults = devicesDefaults()
        let devices = LibraryDevices(defaults: defaults)
        final class Waiting: @unchecked Sendable { var urls: [String] = [] }
        let waiting = Waiting()
        devices.pendingAddons = { waiting.urls }
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), devices: devices) { _ in }
        #expect(await bridge.settings()["devices"]?["\(Self.tvID).pending"] == nil, "nothing waits, no entry")

        waiting.urls = ["https://scout.example/manifest.json", "https://atlas.example/manifest.json"]
        #expect(await bridge.settings()["devices"]?["\(Self.tvID).pending"]
                == .some(.stringArray(["https://atlas.example/manifest.json", "https://scout.example/manifest.json"])))

        waiting.urls = []
        #expect(await bridge.settings()["devices"]?["\(Self.tvID).pending"] == .some(nil),
                "approving the last one clears it on the other devices")
    }

    @Test("other devices' entries apply, unknown fields are kept, mismatches ignored, and any number of removals is followed")
    func test_devicesApply() async {
        let defaults = devicesDefaults()
        let devices = LibraryDevices(defaults: defaults)
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), devices: devices) { _ in }
        let web = "8899aabbccddeeff"
        let malformed = "8899aabbccddeef0"

        await bridge.apply(["devices": ["\(web).name": .string("Mac"), "\(web).kind": .string("browser"),
                                        "\(web).seen": .int(5), "\(web).colour": .string("blue"),
                                        "\(malformed).name": .int(3), "\(malformed).seen": .string("x"),
                                        "nodot": .bool(true)]])
        #expect(devices.devices == [LibraryDevices.Device(id: web, name: "Mac", kind: "browser",
                                                          seen: Date(timeIntervalSince1970: Double(5) / 1000))])
        #expect(await bridge.settings()["devices"]?["\(web).colour"] == .some(.string("blue")), "a field Den doesn't know is kept")

        await bridge.apply(["devices": ["\(web).name": nil, "\(web).kind": nil, "\(web).seen": nil,
                                        "\(web).colour": nil]])
        #expect(!devices.devices.contains { $0.id == web })
        #expect(await bridge.settings()["devices"]?["\(web).name"] == .some(nil), "the removal goes out as null")

        let ids = (0..<6).map { String(format: "%016x", $0 + 1) }
        await bridge.apply(["devices": Dictionary(uniqueKeysWithValues: ids.map { ("\($0).name", ConfigValue?.some(.string("Apple TV"))) })])
        await bridge.apply(["devices": Dictionary(uniqueKeysWithValues: ids.map { ("\($0).name", ConfigValue?.none) })])
        #expect(!devices.devices.contains { ids.contains($0.id) }, "taking devices off the list has no cap")
    }

    @Test("a current TV relists itself immediately after removal; removing a device clears its fields")
    func test_devicesRemoval() async {
        let defaults = devicesDefaults()
        let secure = InMemorySecureStore()
        let devices = LibraryDevices(defaults: defaults, secure: secure)
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), devices: devices) { _ in }
        _ = await bridge.settings()

        await bridge.apply(["devices": ["\(Self.tvID).name": nil, "\(Self.tvID).kind": nil, "\(Self.tvID).seen": nil]])
        #expect(devices.devices.map(\.id) == [Self.tvID])
        #expect(await bridge.settings()["devices"]?["\(Self.tvID).format"] == .some(.int(4)),
                "the next batch relists a current build")

        let relaunched = LibraryDevices(defaults: defaults, secure: secure)
        #expect(relaunched.settings()["\(Self.tvID).name"] == .some(.string("Apple TV")), "lists itself at the next launch")

        let web = "8899aabbccddeeff"
        relaunched.apply(["\(web).name": .string("iPad")])
        relaunched.remove(web)
        #expect(relaunched.settings()["\(web).name"] == .some(nil))
        for field in ["format", "name", "kind", "seen", "pending", "play", "control", "played"] {
            #expect(relaunched.settings()["\(web).\(field)"] == .some(nil))
        }
        #expect(relaunched.devices.map(\.id) == [Self.tvID])
    }

    @Test("a TV holding a library publishes a household play key, keeps it, and makes a new one for a new library key")
    func test_devicesPlayKey() {
        let defaults = devicesDefaults()
        let secure = InMemorySecureStore()
        final class Library: @unchecked Sendable { var id: String? }
        let library = Library()
        let devices = LibraryDevices(defaults: defaults, libraryID: { library.id }, secure: secure)
        #expect(devices.settings()["\(Self.tvID).play"] == nil, "no library, no key")
        #expect(devices.selfPlayKey == nil)

        library.id = "lib-one"
        _ = devices.settings()
        let first = devices.selfPlayKey
        #expect(first?.count == 32)
        _ = devices.settings()
        #expect(LibraryDevices(defaults: defaults, libraryID: { library.id }, secure: secure).selfPlayKey == first,
                "kept across sync passes and launches")

        library.id = "lib-two"
        _ = devices.settings()
        #expect(devices.selfPlayKey?.count == 32)
        #expect(devices.selfPlayKey != first, "a device shut out by the reset knows the old key")

        devices.apply(["\(Self.tvID).play": .int(3)])
        #expect(devices.selfPlayKey != nil, "a wrongly typed key from elsewhere is ignored")
    }

    @Test("the TV's own name is what it lists, and an empty name goes back to Apple TV; a pushed play stamps played")
    func test_devicesNameAndPlayed() {
        let defaults = devicesDefaults()
        let devices = LibraryDevices(defaults: defaults, now: { Date(timeIntervalSince1970: 1_789_000_000) })
        devices.rename("  Living room\n")
        #expect(devices.settings()["\(Self.tvID).name"] == .some(.string("Living room")))
        #expect(LibraryDevices(defaults: defaults).selfName == "Living room", "kept across launches")
        devices.rename("")
        #expect(devices.settings()["\(Self.tvID).name"] == .some(.string("Apple TV")))

        devices.markPlayed()
        #expect(devices.settings()["\(Self.tvID).played"] == .some(.int(1_789_000_000_000)))
    }

    @Test("the previous build's managed settings are the old preferences, keys and plugins, and none of the new ones")
    func test_legacyManagedSettings() async {
        let legacy = SettingsLogBridge.legacyManaged
        #expect(legacy.contains("prefs/den.hideWatched") && legacy.contains("keys/tmdb") && legacy.contains("plugins/*"))
        for added in ["prefs/den.maturityCeiling", "prefs/den.hasExplicitSubtitlePreference",
                      "prefs/\(InterfaceLanguageContract.key)",
                      "keys/parentalPIN", "keys/jellyfin", "keys/plex", "servers/jellyfin",
                      "servers/jellyfin.user", "trust/*", "devices/*"] {
            #expect(!legacy.contains(added), "\(added)")
        }
        let prefs = Set(UserPreferences.syncedDefaultsTypes.keys.map { "prefs/\($0)" })
        #expect(prefs.subtracting(legacy) == ["prefs/den.maturityCeiling",
                                             "prefs/den.hasExplicitSubtitlePreference",
                                             "prefs/\(InterfaceLanguageContract.key)"],
                "every other synced preference was managed before")
    }

    @Test("reports wanted addons, and one no longer wanted as removed")
    func test_reportsPlugins() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let addons = AddonStore(defaults: defaults, secure: InMemorySecureStore())
        let (one, two) = (URL(string: "https://one.example/manifest.json")!, URL(string: "https://two.example/manifest.json")!)
        addons.add(one)
        addons.offer(two)
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), addons: addons) { _ in }
        #expect(await bridge.settings()["plugins"] == [one.absoluteString: .bool(true), two.absoluteString: .bool(true)])

        addons.decline(two)
        let plugins = await bridge.settings()["plugins"] ?? [:]
        #expect(plugins[two.absoluteString] == .some(nil), "a declined addon goes out as removed")
    }

    @Test("the addons reported before move out of UserDefaults into the Keychain")
    func test_reportedMovesToKeychain() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let gone = "https://gone.example/manifest.json"
        defaults.set([gone], forKey: SettingsLogBridge.legacyReportedKey)
        let keychain = Keychain()
        let addons = AddonStore(defaults: defaults, secure: InMemorySecureStore())
        let bridge = SettingsLogBridge(defaults: defaults, secure: keychain, addons: addons) { _ in }
        let plugins = await bridge.settings()["plugins"] ?? [:]
        #expect(plugins[gone] == .some(nil), "one reported before still goes out as removed")
        #expect(defaults.object(forKey: SettingsLogBridge.legacyReportedKey) == nil)
        let stored = keychain.values[.reportedAddonURLs].flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }
        #expect(stored == [gone])
    }

    @Test("a key another device changed is announced by name")
    func test_changeNotice() {
        #expect(SettingsLogBridge.changeNotice([]) == nil)
        #expect(SettingsLogBridge.changeNotice(["tmdb"]) == "Another of your devices changed your TMDB key.")
        let notice = SettingsLogBridge.changeNotice(["cfAccessId", "cfAccessSecret", "simkl"]) ?? ""
        #expect(notice.contains("SIMKL sign-in") && notice.contains("away-from-home token"))
        #expect(notice.components(separatedBy: "away-from-home token").count == 2, "the token's two halves, named once")
    }

    @Test("an addon added elsewhere waits for approval; a burst of removals isn't followed")
    func test_appliesPlugins() async {
        let defaults = UserDefaults(suiteName: "settings-log-\(UUID())")!
        let addons = AddonStore(defaults: defaults, secure: InMemorySecureStore())
        let urls = (0..<7).map { URL(string: "https://addon\($0).example/manifest.json")! }
        urls.forEach { addons.add($0) }
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), addons: addons) { _ in }
        let added = URL(string: "https://new.example/manifest.json")!

        await bridge.apply(["plugins": [added.absoluteString: .bool(true), urls[0].absoluteString: nil]])
        #expect(addons.pending == [added])
        #expect(!addons.manifestURLs.contains(urls[0]))

        let burst = Dictionary(uniqueKeysWithValues: urls.dropFirst().map { ($0.absoluteString, ConfigValue?.none) })
        await bridge.apply(["plugins": burst])
        #expect(addons.manifestURLs == Array(urls.dropFirst()), "six removals at once is over the cap")
    }
}
