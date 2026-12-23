import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// A profile's settings that start from a household's: it seeds what is still undecided once a pull has read the whole
/// log, as the Apple TV's profile bridge does, and records what each pull told it.
actor SeedingSettings: SettingsSyncing {
    private var prefs: [String: ConfigValue?]
    private let seed: [String: ConfigValue]
    private(set) var pulls: [(reachedHead: Bool, held: Set<String>)] = []

    init(prefs: [String: ConfigValue?], seed: [String: ConfigValue]) {
        self.prefs = prefs
        self.seed = seed
    }

    func value(_ key: String) -> ConfigValue? { prefs[key].flatMap { $0 } }

    func settings() -> [String: [String: ConfigValue?]] { ["prefs": prefs] }

    func apply(_ changes: [String: [String: ConfigValue?]]) {
        for (key, value) in changes["prefs"] ?? [:] { prefs.updateValue(value, forKey: key) }
    }

    func pulled(reachedHead: Bool, held: [String: Set<String>]) {
        pulls.append((reachedHead, held["prefs"] ?? []))
        guard reachedHead else { return }
        for (key, value) in seed where prefs[key].flatMap({ $0 }) == nil && !(held["prefs"] ?? []).contains(key) {
            prefs.updateValue(value, forKey: key)
        }
    }
}

@Suite("A profile seeds its settings after the first pull")
struct SettingsSeedOnPullTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 12, count: 32)))
    private let edge = FakeLibraryEdge()
    private static let unset: [String: ConfigValue?] = [
        "den.watchRegion": nil, "den.hideWatched": nil, "den.hideAnime": nil,
    ]

    private func device(_ id: String, settings: any SettingsSyncing) throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: InMemoryLibraryStore(), settings: settings, client: client, keys: keys,
                              device: id, statePath: ":memory:")
    }

    private func storedPrefs() throws -> SettingsRow? {
        let k = LibraryWire.hex(LibraryWire.rowMac("set:prefs", keys: keys))
        guard let entry = edge.state.withLock({ $0.rows[k] }) else { return nil }
        return try LibraryWire.openRow(k: k, v: entry.v, keys: keys).settings
    }

    @Test("the library's own members, a cleared one included, are never overwritten by the seed")
    func seedsOnlyWhatTheLogDoesNotHold() async throws {
        // The web decided a region, and cleared hide-anime: both are the profile's own decisions.
        let web = FakeSettings(["prefs": ["den.watchRegion": .some(.string("SE")), "den.hideAnime": .some(.bool(true))]])
        let onWeb = try device("web1", settings: web)
        await onWeb.sync()
        await web.set("prefs", "den.hideAnime", nil)
        await onWeb.sync()

        let tv = SeedingSettings(prefs: Self.unset, seed: [
            "den.watchRegion": .string("FI"), "den.hideAnime": .bool(true), "den.hideWatched": .bool(true),
        ])
        let onTV = try device("tv01", settings: tv)
        await onTV.sync()

        let pull = try #require(await tv.pulls.first)
        #expect(pull.reachedHead, "the seed waited for a pull that read the whole log")
        #expect(pull.held == ["den.watchRegion", "den.hideAnime"], "the log's members, the cleared one too")
        #expect(await tv.value("den.watchRegion") == .string("SE"), "the library's region stands")
        #expect(await tv.value("den.hideAnime") == nil, "a cleared setting is a decision")
        #expect(await tv.value("den.hideWatched") == .bool(true), "what nobody decided starts from the household's")

        // The seeded value is pushed in the same sync, beside the members it left alone.
        let stored = try #require(try storedPrefs())
        #expect(stored.values["den.hideWatched"]?.value == .some(.bool(true)))
        #expect(stored.values["den.watchRegion"]?.value == .some(.string("SE")))
    }

    @Test("an empty library is seeded whole once its pull has reached the head")
    func seedsAnEmptyLibrary() async throws {
        let tv = SeedingSettings(prefs: Self.unset, seed: ["den.watchRegion": .string("FI")])
        let onTV = try device("tv02", settings: tv)
        await onTV.sync()
        #expect(await tv.pulls.allSatisfy { $0.held.isEmpty })
        #expect(await tv.value("den.watchRegion") == .string("FI"))
        #expect(try storedPrefs()?.values["den.watchRegion"]?.value == .some(.string("FI")))
    }
}
