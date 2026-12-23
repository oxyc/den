import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// A device's settings as a build that manages more of them than the last one sees them: `groups` is what it
/// manages now, `legacy` what the build before managed ("group/key", "group/*" for an open group).
actor UpgradingSettings: SettingsSyncing {
    private(set) var groups: [String: [String: ConfigValue?]]
    nonisolated let legacy: Set<String>
    nonisolated let logFirst: Set<String>
    private(set) var applied: [[String: [String: ConfigValue?]]] = []

    init(_ groups: [String: [String: ConfigValue?]], legacy: Set<String>, logFirst: Set<String> = []) {
        self.groups = groups
        self.legacy = legacy
        self.logFirst = logFirst
    }

    nonisolated var legacyManagedSettings: Set<String> { legacy }
    nonisolated var logFirstSettings: Set<String> { logFirst }

    func manage(_ groups: [String: [String: ConfigValue?]]) { self.groups = groups }
    func set(_ name: String, _ key: String, _ value: ConfigValue?) { groups[name, default: [:]].updateValue(value, forKey: key) }
    func value(_ name: String, _ key: String) -> ConfigValue? { groups[name]?[key].flatMap { $0 } }
    func settings() -> [String: [String: ConfigValue?]] { groups }
    func apply(_ changes: [String: [String: ConfigValue?]]) {
        applied.append(changes)
        for (name, values) in changes {
            for (key, value) in values { set(name, key, value) }
        }
    }
}

@Suite("Settings a newer build starts managing")
struct SettingsMigrationTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 13, count: 32)))
    private let edge = FakeLibraryEdge()

    private func device(_ id: String, settings: any SettingsSyncing) throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: InMemoryLibraryStore(), settings: settings, client: client, keys: keys,
                              device: id, statePath: ":memory:")
    }

    @Test("a newly managed log-first setting is handed the log's differing value even where the device holds its own")
    func test_logFirstSettingsMeetTheLog() async throws {
        let web = FakeSettings(["prefs": ["den.maturityCeiling": .some(.string("pg13")), "den.other": .some(.string("web"))]])
        let tv = UpgradingSettings(["prefs": ["den.hideWatched": nil]], legacy: ["prefs/den.hideWatched"],
                                   logFirst: ["prefs/den.maturityCeiling"])
        let (onWeb, onTV) = (try device("web1", settings: web), try device("tv01", settings: tv))
        await onWeb.sync()
        await onTV.sync()

        await tv.manage(["prefs": ["den.hideWatched": nil, "den.maturityCeiling": .some(.string("r")),
                                   "den.other": .some(.string("tv"))]])
        await onTV.sync()
        let migration = await tv.applied.last?["prefs"] ?? [:]
        #expect(migration["den.maturityCeiling"] == .some(.string("pg13")), "handed to the device's own rules")
        #expect(!migration.keys.contains("den.other"), "for any other setting the device's own value stands")
        await onWeb.sync()
        #expect(await web.value("prefs", "den.other") == .string("tv"))
    }

    @Test("values the log already held for a newly managed setting are applied once, before the TV's first push")
    func test_newlyManagedSettingsTakeTheLogsValue() async throws {
        let addon = "https://atlas.example/manifest.json"
        let key = ConfigValue.string(Data(repeating: 7, count: 32).base64EncodedString())
        let web = FakeSettings(["prefs": ["den.maturityCeiling": .some(.string("pg13")), "den.hideWatched": .some(.bool(true)),
                                          "den.newToggle": .some(.bool(true))],
                                "trust": [addon: .some(key)]])
        let tv = UpgradingSettings(["prefs": ["den.hideWatched": nil]], legacy: ["prefs/den.hideWatched"])
        let (onWeb, onTV) = (try device("web1", settings: web), try device("tv01", settings: tv))
        await onWeb.sync()
        await onTV.sync()
        #expect(await tv.value("prefs", "den.hideWatched") == .bool(true), "a setting the old build managed arrived as ever")

        // The upgrade: the ceiling and the trust group are managed now, and the TV already has its own newToggle.
        await tv.manage(["prefs": ["den.hideWatched": .some(.bool(true)), "den.maturityCeiling": nil,
                                   "den.newToggle": .some(.bool(false))],
                         "trust": [:]])
        await onTV.sync()
        #expect(await tv.value("prefs", "den.maturityCeiling") == .string("pg13"))
        #expect(await tv.value("trust", addon) == key)
        #expect(await tv.value("prefs", "den.newToggle") == .bool(false), "a value the TV holds is its own")

        await onWeb.sync()
        #expect(await web.value("prefs", "den.maturityCeiling") == .string("pg13"), "the TV's push didn't stamp its empty value over it")
        #expect(await web.value("trust", addon) == key)

        let migrations = await tv.applied.count
        await tv.set("prefs", "den.maturityCeiling", nil)
        await onTV.sync()
        await onWeb.sync()
        #expect(await tv.applied.count == migrations, "the migration runs once")
        #expect(await web.value("prefs", "den.maturityCeiling") == nil, "a later clear on the TV goes out")
    }
}
