import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// A device's settings kept like the app keeps them: each group's managed settings, a cleared one present as nil.
actor FakeSettings: SettingsSyncing {
    private(set) var groups: [String: [String: ConfigValue?]]

    init(_ groups: [String: [String: ConfigValue?]]) { self.groups = groups }

    func set(_ name: String, _ key: String, _ value: ConfigValue?) {
        groups[name, default: [:]].updateValue(value, forKey: key)
    }

    func value(_ name: String, _ key: String) -> ConfigValue? { groups[name]?[key].flatMap { $0 } }

    func settings() -> [String: [String: ConfigValue?]] { groups }

    func apply(_ changes: [String: [String: ConfigValue?]]) {
        for (name, values) in changes {
            for (key, value) in values { set(name, key, value) }
        }
    }
}

@Suite("Settings rows in the record log (P2)")
struct SettingsSyncTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 11, count: 32)))
    private let edge = FakeLibraryEdge()
    private static let unset: [String: ConfigValue?] = ["den.hideWatched": nil, "den.minReleaseYear": nil, "den.hideAnime": nil]

    private func device(_ id: String, settings: FakeSettings) throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: InMemoryLibraryStore(), settings: settings, client: client, keys: keys,
                              device: id, statePath: ":memory:")
    }

    private func storedPrefs() throws -> SettingsRow? {
        let k = LibraryWire.hex(LibraryWire.rowMac("set:prefs", keys: keys))
        guard let entry = edge.state.withLock({ $0.rows[k] }) else { return nil }
        return try LibraryWire.openRow(k: k, v: entry.v, keys: keys).settings
    }

    @Test("subtitle pair receives one stamp above skewed prior members")
    func subtitlePairHasOneStamp() throws {
        let preferred = SubtitlePreferenceContract.preferredLanguageKey
        let explicit = SubtitlePreferenceContract.explicitPreferenceKey
        let known = SettingsRow(schema: 3, name: "prefs", values: [
            preferred: WireStamped(.string("sv"), at: WireStamp(t: 900, c: 0, d: "web1")),
            explicit: WireStamped(.bool(true), at: WireStamp(t: 4_000, c: 0, d: "tv01")),
        ])
        let row = SettingsRow(
            name: "prefs", managed: [preferred: nil, explicit: .bool(true)], device: "phone1",
            known: known, now: Date(timeIntervalSince1970: 1)
        )

        let preferredStamp = try #require(row.values[preferred]?.at)
        #expect(preferredStamp == row.values[explicit]?.at)
        #expect(preferredStamp.t == 4_001, "clock skew cannot split the atomic pair")
        #expect(row.values[preferred]?.value == .some(nil))
        #expect(row.values[explicit]?.value == .some(.bool(true)))
    }

    @Test("a setting changed on one TV reaches the other, and a cleared one clears there")
    func test_changeAndClearTravel() async throws {
        var onA = Self.unset
        onA["den.hideWatched"] = .some(.bool(true))
        onA["den.minReleaseYear"] = .some(.int(1990))
        let (settingsA, settingsB) = (FakeSettings(["prefs": onA]), FakeSettings(["prefs": Self.unset]))
        let (tvA, tvB) = (try device("aaaa", settings: settingsA), try device("bbbb", settings: settingsB))
        await tvA.sync()
        await tvB.sync()
        #expect(await settingsB.value("prefs", "den.hideWatched") == .bool(true))
        #expect(await settingsB.value("prefs", "den.minReleaseYear") == .int(1990))

        await settingsA.set("prefs", "den.minReleaseYear", nil)
        await tvA.sync()
        await tvB.sync()
        #expect(await settingsB.value("prefs", "den.minReleaseYear") == nil)
        #expect(try storedPrefs()?.values["den.minReleaseYear"]?.value == .some(nil), "the clear is a stamped null")
    }

    @Test("a change made here since the last sync beats one that arrived meanwhile, and wins everywhere")
    func test_localChangeWins() async throws {
        let (settingsA, settingsB) = (FakeSettings(["prefs": Self.unset]), FakeSettings(["prefs": Self.unset]))
        let (tvA, tvB) = (try device("aaaa", settings: settingsA), try device("bbbb", settings: settingsB))
        await settingsA.set("prefs", "den.hideWatched", .bool(false))
        await tvA.sync()
        await tvB.sync()

        await settingsA.set("prefs", "den.hideAnime", .bool(true))
        await tvA.sync()
        await settingsB.set("prefs", "den.hideAnime", .bool(false))   // not yet synced when A's change arrives
        await tvB.sync()
        #expect(await settingsB.value("prefs", "den.hideAnime") == .bool(false))
        await tvA.sync()
        #expect(await settingsA.value("prefs", "den.hideAnime") == .bool(false))
    }

    @Test("settings a device doesn't manage survive its writes")
    func test_unmanagedSettingsSurvive() async throws {
        let web = FakeSettings(["prefs": ["web.gridSize": .some(.int(3))]])
        let tv = FakeSettings(["prefs": Self.unset])
        let (onWeb, onTV) = (try device("web1", settings: web), try device("tv01", settings: tv))
        await onWeb.sync()
        await onTV.sync()
        await tv.set("prefs", "den.hideWatched", .bool(true))
        await onTV.sync()
        let stored = try #require(try storedPrefs())
        #expect(stored.values["web.gridSize"]?.value == .some(.int(3)))
        #expect(stored.values["den.hideWatched"]?.value == .some(.bool(true)))
        #expect(await tv.settings()["prefs"]?["web.gridSize"] == nil, "the TV was never handed a setting it doesn't manage")
    }

    /// The state file and its write-ahead log as text, to look for a secret in.
    private func onDisk(_ path: String) -> String {
        [path, path + "-wal"].compactMap { FileManager.default.contents(atPath: $0) }
            .map { String(decoding: $0, as: UTF8.self) }.joined()
    }

    @Test("a settings row is kept sealed on disk, and read back after a relaunch")
    func test_settingsSealedAtRest() async throws {
        try await withLibraryLogFixture(prefix: "settings-sealed") { fixture in
            let secret = "TMDB-TOKEN-7f3a9c"
            let settings = FakeSettings(["keys": ["tmdb": .some(.string(secret))]])
            let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
            let log = try fixture.log { path in
                try LibraryLog(store: InMemoryLibraryStore(), settings: settings, client: client, keys: keys,
                               device: "aaaa", statePath: path)
            }
            await log.sync()
            #expect(!onDisk(fixture.statePath).contains(secret))

            let relaunched = try fixture.log { path in
                try LibraryLog(store: InMemoryLibraryStore(), settings: settings, client: client, keys: keys,
                               device: "aaaa", statePath: path)
            }
            let k = LibraryWire.hex(LibraryWire.rowMac("set:keys", keys: keys))
            #expect(await relaunched.known[k]?.row.settings?.values["tmdb"]?.value == .some(.string(secret)))
        }
    }

    @Test("a settings row an older build kept in the clear is sealed at the next launch")
    func test_plainSettingsSealedOnLaunch() async throws {
        try await withLibraryLogFixture(prefix: "settings-plaintext-upgrade") { fixture in
            let secret = "TMDB-KEY-51d2e0"
            let k = LibraryWire.hex(LibraryWire.rowMac("set:keys", keys: keys))
            let row = WireRow.settings(SettingsRow(
                schema: 1, name: "keys",
                values: ["tmdb": WireStamped(.string(secret), at: WireStamp(t: 1, c: 0, d: "aaaa"))]
            ))
            do {
                let older = try KeyValueTable(path: fixture.statePath, table: "library_log_\(keys.id)")
                try older.apply(put: [
                    (key: "row:" + k, value: try JSONEncoder().encode(LibraryLog.Known(seq: 1, row: row))),
                ])
            }
            #expect(onDisk(fixture.statePath).contains(secret), "the older build's copy")

            let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
            let log = try fixture.log { path in
                try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys,
                               device: "aaaa", statePath: path)
            }
            #expect(await log.known[k]?.row == row)
            #expect(!onDisk(fixture.statePath).contains(secret))
        }
    }

    @Test("an entry in an open group reaches a device that has never had it, and its removal follows")
    func test_openGroupEntriesTravel() async throws {
        let addon = "https://addon.example/manifest.json"
        let (web, tv) = (FakeSettings(["plugins": [addon: .some(.bool(true))]]), FakeSettings(["plugins": [:]]))
        let (onWeb, onTV) = (try device("web1", settings: web), try device("tv01", settings: tv))
        await onWeb.sync()
        await onTV.sync()
        #expect(await tv.value("plugins", addon) == .bool(true))

        await web.set("plugins", addon, nil)
        await onWeb.sync()
        await onTV.sync()
        #expect(await tv.value("plugins", addon) == nil)
    }

    @Test("a signing key pinned on one device reaches a device that never had it, and its unpin follows")
    func test_trustIsOpenGroup() async throws {
        let addon = "https://atlas.example/manifest.json"
        let key = ConfigValue.string(Data(repeating: 7, count: 32).base64EncodedString())
        let (web, tv) = (FakeSettings(["trust": [addon: .some(key)]]), FakeSettings(["trust": [:]]))
        let (onWeb, onTV) = (try device("web1", settings: web), try device("tv01", settings: tv))
        await onWeb.sync()
        await onTV.sync()
        #expect(await tv.value("trust", addon) == key)

        await web.set("trust", addon, nil)
        await onWeb.sync()
        await onTV.sync()
        #expect(await tv.value("trust", addon) == nil)
    }

    @Test("a device listed by one device reaches a device that never saw it, and clearing it follows")
    func test_devicesIsOpenGroup() async throws {
        let (web, tv) = (FakeSettings(["devices": ["web1.name": .some(.string("Mac"))]]), FakeSettings(["devices": [:]]))
        let (onWeb, onTV) = (try device("web1", settings: web), try device("tv01", settings: tv))
        await onWeb.sync()
        await onTV.sync()
        #expect(await tv.value("devices", "web1.name") == .string("Mac"))

        await web.set("devices", "web1.name", nil)
        await onWeb.sync()
        await onTV.sync()
        #expect(await tv.value("devices", "web1.name") == nil)
    }
}
