import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// den-edge's `/lib` record log in memory: per-row compare-and-set on `base`, one sequence counter, changes in
/// sequence order.
private final class MemoryEdge: HTTPClient, @unchecked Sendable {
    private struct Row { let k: String; let seq: Int; let v: String }
    private let lock = NSLock()
    private var rows: [String: Row] = [:]
    private var head = 0
    private var token: String?

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let sent = request.value(forHTTPHeaderField: "x-den-library-token") ?? ""
        let body: [String: Any] = lock.withLock {
            if url.path.hasSuffix("/changes") {
                let since = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "since" }?.value.flatMap { Int($0) } ?? 0
                let entries = rows.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
                    .map { ["k": $0.k, "seq": $0.seq, "v": $0.v] as [String: Any] }
                return ["entries": entries, "head": head, "more": false, "generation": "gen1"]
            }
            token = token ?? sent
            let writes = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: [[String: Any]]])?["writes"] ?? []
            var applied: [[String: Any]] = [], conflicts: [[String: Any]] = []
            for write in writes {
                guard let k = write["k"] as? String, let base = write["base"] as? Int, let v = write["v"] as? String else { continue }
                guard (rows[k]?.seq ?? 0) == base else {
                    conflicts.append(["k": k, "seq": rows[k]?.seq ?? 0, "v": rows[k]?.v ?? NSNull()])
                    continue
                }
                head += 1
                rows[k] = Row(k: k, seq: head, v: v)
                applied.append(["k": k, "seq": head])
            }
            return ["head": head, "applied": applied, "conflicts": conflicts, "generation": "gen1"]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (try JSONSerialization.data(withJSONObject: body), response)
    }
}

/// The web app's side of the settings rows: whatever it was last told or set.
private actor WebSettings: SettingsSyncing {
    var groups: [String: [String: ConfigValue?]]
    init(_ groups: [String: [String: ConfigValue?]]) { self.groups = groups }
    func set(_ name: String, _ key: String, _ value: ConfigValue?) { groups[name, default: [:]].updateValue(value, forKey: key) }
    func value(_ name: String, _ key: String) -> ConfigValue? { groups[name]?[key].flatMap { $0 } }
    func settings() -> [String: [String: ConfigValue?]] { groups }
    func apply(_ changes: [String: [String: ConfigValue?]]) {
        for (name, values) in changes { for (key, value) in values { set(name, key, value) } }
    }
}

private final class Keychain: SecureStore, @unchecked Sendable {
    var values: [SecretKey: String] = [:]
    var refusingWrites: Set<SecretKey> = []
    func string(for key: SecretKey) -> String? { values[key] }
    func set(_ value: String?, for key: SecretKey) -> Bool {
        guard !refusingWrites.contains(key) else { return false }
        values[key] = value
        return true
    }
    func removeAll() { values = [:] }
}

/// A PIN and limit change from another device, through the real record log: held on the TV, published as held,
/// and every later change still arriving.
@MainActor
@Suite("Held parental changes through the record log")
struct SettingsLogRoundTripTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 5, count: 32)))
    private let edge = MemoryEdge()

    private func log(_ device: String, _ settings: any SettingsSyncing, statePath: String = ":memory:") throws -> LibraryLog {
        let client = LibraryLogClient(http: edge, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: InMemoryLibraryStore(), settings: settings, client: client, keys: keys,
                              device: device, statePath: statePath)
    }

    @Test("a refused incoming credential stays remote and retries instead of being overwritten")
    func test_credentialRefusalRetriesFromLogCursor() async throws {
        let web = WebSettings(["keys": ["tmdb": nil]])
        let keychain = Keychain()
        keychain.values[.tmdbAPIKey] = "old-tmdb"
        let defaults = UserDefaults(suiteName: "settings-refusal-roundtrip-\(UUID())")!
        let bridge = SettingsLogBridge(defaults: defaults, secure: keychain) { _ in }
        let (onWeb, tv) = (try log("web1", web), try log("tv01", bridge))

        // Both devices agree first: a value the TV has never synced is its own, and goes out over the log's.
        await tv.sync()
        await onWeb.sync()
        #expect(await web.value("keys", "tmdb") == .string("old-tmdb"))

        await web.set("keys", "tmdb", .string("new-tmdb"))
        await onWeb.sync()
        keychain.refusingWrites = [.tmdbAPIKey]
        await tv.sync()
        #expect(keychain.values[.tmdbAPIKey] == "old-tmdb")
        await onWeb.sync()
        #expect(await web.value("keys", "tmdb") == .string("new-tmdb"),
                "the TV must not restamp its stale value over the refused remote edit")

        keychain.refusingWrites = []
        await tv.sync()
        #expect(keychain.values[.tmdbAPIKey] == "new-tmdb", "the saved cursor retries the same remote edit")
    }

    @Test("refused PIN and server stores keep the real log cursor retryable through durable reopen")
    func test_pinAndServerRefusalRetryFromLogCursor() async throws {
        let remotePIN = ParentalControls.hashPIN("9876")
        let web = WebSettings([
            "keys": ["parentalPIN": nil, "jellyfin": nil],
            "servers": ["jellyfin": nil, "jellyfin.user": nil],
        ])
        let keychain = Keychain()
        let localPIN = ParentalControls.hashPIN("1234")
        keychain.values[.parentalPIN] = localPIN
        let defaults = UserDefaults(suiteName: "settings-pin-server-refusal-\(UUID())")!
        let store = ServerStore(defaults: defaults, secure: keychain)
        #expect(store.save(ConnectedServer(
            kind: .jellyfin, url: URL(string: "https://old.example")!, userID: "old-user", token: "old-token"
        )))
        let bridge = SettingsLogBridge(
            defaults: defaults, secure: keychain, servers: store, checkServer: { _ in }, onApplied: { _ in }
        )
        let (onWeb, tv) = (try log("web2", web), try log("tv02", bridge))

        // Both devices agree first, so what the web sends next is an edit made elsewhere, not the TV's own.
        await tv.sync()
        await onWeb.sync()
        #expect(await web.value("keys", "parentalPIN") == .string(localPIN))
        #expect(await web.value("servers", "jellyfin") == .string("https://old.example"))

        await web.set("keys", "parentalPIN", .string(remotePIN))
        await web.set("keys", "jellyfin", .string("new-token"))
        await web.set("servers", "jellyfin", .string("https://new.example"))
        await web.set("servers", "jellyfin.user", .string("new-user"))
        await onWeb.sync()
        keychain.refusingWrites = [.pendingParentalPIN, .jellyfinToken]
        await tv.sync()
        #expect(keychain.values[.pendingParentalPIN] == nil)
        #expect(store.servers.first?.url.host == "old.example")
        await onWeb.sync()
        #expect(await web.value("keys", "parentalPIN") == .string(remotePIN))
        #expect(await web.value("servers", "jellyfin") == .string("https://new.example"))

        keychain.refusingWrites = []
        await tv.sync()
        #expect(keychain.values[.pendingParentalPIN] == remotePIN)
        let reopened = ServerStore(defaults: defaults, secure: keychain)
        #expect(reopened.servers.first?.url.host == "new.example")
        #expect(reopened.servers.first?.token == "new-token")
    }

    @Test("unpins another device made in separate writes all reach the TV; one write unpinning six doesn't")
    func test_trustCapCountsWrites() async throws {
        let urls = (0..<6).map { "https://addon\($0).example/manifest.json" }
        let key = ConfigValue.string(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())
        let web = WebSettings(["trust": Dictionary(uniqueKeysWithValues: urls.map { ($0, ConfigValue?.some(key)) })])
        let defaults = UserDefaults(suiteName: "settings-trust-\(UUID())")!
        let trust = TrustedKeyStore(defaults: defaults)
        let bridge = SettingsLogBridge(defaults: defaults, secure: Keychain(), trust: trust) { _ in }
        let (onWeb, tv) = (try log("web1", web), try log("tv01", bridge))
        await onWeb.sync()
        await tv.sync()
        #expect(trust.pins.count == 6)

        for url in urls { await web.set("trust", url, nil) }
        await onWeb.sync()
        await tv.sync()
        #expect(trust.pins.count == 6, "one write unpinning six is refused")
        await onWeb.sync()
        #expect(await web.value("trust", urls[0]) == key, "and the TV's pins went back out")

        // The TV is off for a week while the web unpins one plugin at a time.
        for url in urls {
            await web.set("trust", url, nil)
            await onWeb.sync()
            try await Task.sleep(for: .milliseconds(3))
        }
        await tv.sync()
        #expect(trust.pins.isEmpty, "every separate unpin applies")
    }

    /// A TV that synced on the build before these settings were managed, then upgraded to `bridge`.
    private func upgradedTV(_ bridge: SettingsLogBridge, fixture: SQLiteTestRoot) async throws {
        let path = fixture.root.appendingPathComponent("upgrade.sqlite").path
        let before = try log("tv01", WebSettings(["prefs": ["den.hideWatched": nil]]), statePath: path)
        fixture.observe(before)
        await before.sync()
        let upgraded = try log("tv01", bridge, statePath: path)
        fixture.observe(upgraded)
        await upgraded.sync()
    }

    @Test("after an upgrade a TV at R meets the log's PG-13: the stricter limit applies, and the log's PIN waits")
    func test_upgradeStricterLogLimitApplies() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "settings-upgrade") }) { fixture in
        let webPIN = ParentalControls.hashPIN("9999")
        let web = WebSettings(["prefs": ["den.maturityCeiling": .some(.string("pg13"))],
                               "keys": ["parentalPIN": .some(.string(webPIN))]])
        let onWeb = try log("web1", web)
        await onWeb.sync()

        let defaults = UserDefaults(suiteName: "settings-upgrade-\(UUID())")!
        defaults.set("r", forKey: "den.maturityCeiling")
        let keychain = Keychain()
        keychain.values[.parentalPIN] = "1234"   // plain, as the build before stored it
        try await upgradedTV(SettingsLogBridge(defaults: defaults, secure: keychain) { _ in }, fixture: fixture)

        #expect(defaults.string(forKey: "den.maturityCeiling") == "pg13", "the log's stricter limit applies")
        let tvPIN = keychain.values[.parentalPIN] ?? ""
        #expect(ParentalControls.isHash(tvPIN) && ParentalControls.matches("1234", stored: tvPIN), "the TV keeps its PIN")
        #expect(keychain.values[.pendingParentalPIN] == webPIN, "the log's PIN waits for the TV's")
        await onWeb.sync()
        #expect(await web.value("prefs", "den.maturityCeiling") == .string("pg13"), "the TV's R didn't win")
        #expect(await web.value("keys", "parentalPIN") == .string(webPIN), "nor its old PIN")
        }
    }

    @Test("after an upgrade a looser limit in the log waits for the PIN, and the TV doesn't write its own over it")
    func test_upgradeLooserLogLimitWaits() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "settings-upgrade") }) { fixture in
        let web = WebSettings(["prefs": ["den.maturityCeiling": .some(.string("r"))]])
        let onWeb = try log("web1", web)
        await onWeb.sync()

        let defaults = UserDefaults(suiteName: "settings-upgrade-\(UUID())")!
        defaults.set("pg13", forKey: "den.maturityCeiling")
        let keychain = Keychain()
        keychain.values[.parentalPIN] = ParentalControls.hashPIN("1234")
        try await upgradedTV(SettingsLogBridge(defaults: defaults, secure: keychain) { _ in }, fixture: fixture)

        #expect(defaults.string(forKey: "den.maturityCeiling") == "pg13", "the TV keeps its stricter limit")
        #expect(defaults.string(forKey: ParentalControls.heldCeilingKey) == "r", "the log's looser one waits")
        await onWeb.sync()
        #expect(await web.value("prefs", "den.maturityCeiling") == .string("r"))
        }
    }

    @Test("after an upgrade the TV takes the PIN, limit and server the log already held, through their own paths")
    func test_upgradeTakesWhatTheLogHeld() async throws {
        try await withRetiredSQLiteFixture({ try SQLiteTestRoot(prefix: "settings-upgrade") }) { fixture in
        let pin = ParentalControls.hashPIN("4321")
        let web = WebSettings(["prefs": ["den.maturityCeiling": .some(.string("pg13"))],
                               "keys": ["parentalPIN": .some(.string(pin)), "jellyfin": .some(.string("tok1"))],
                               "servers": ["jellyfin": .some(.string("https://jelly.example")), "jellyfin.user": .some(.string("u1"))]])
        try await log("web1", web).sync()

        // The build before: it managed none of these, so it read the rows and applied nothing.
        let path = fixture.root.appendingPathComponent("upgrade.sqlite").path
        let before = WebSettings(["prefs": ["den.hideWatched": nil]])
        let beforeUpgrade = try log("tv01", before, statePath: path)
        fixture.observe(beforeUpgrade)
        await beforeUpgrade.sync()

        let defaults = UserDefaults(suiteName: "settings-upgrade-\(UUID())")!
        let keychain = Keychain()
        let store = ServerStore(defaults: defaults, secure: InMemorySecureStore())
        final class Checked: @unchecked Sendable { var servers: [ConnectedServer] = [] }
        let checked = Checked()
        let bridge = SettingsLogBridge(defaults: defaults, secure: keychain, servers: store,
                                       checkServer: { checked.servers.append($0) }, onApplied: { _ in })
        let onWeb = try log("web1", web)
        let upgraded = try log("tv01", bridge, statePath: path)
        fixture.observe(upgraded)
        await upgraded.sync()

        #expect(defaults.string(forKey: "den.maturityCeiling") == "pg13")
        #expect(keychain.values[.parentalPIN] == pin, "a TV with no PIN takes the log's")
        #expect(checked.servers.map(\.url.host) == ["jelly.example"], "the server went through its check")
        #expect(store.servers.first?.token == "tok1")
        await onWeb.sync()
        #expect(await web.value("prefs", "den.maturityCeiling") == .string("pg13"), "the TV's first push kept the web's values")
        #expect(await web.value("keys", "parentalPIN") == .string(pin))
        #expect(await web.value("servers", "jellyfin") == .string("https://jelly.example"))
        }
    }

    @Test("each later change reaches the TV while one is held, the TV never undoes it, and a return to its own drops it")
    func test_heldChangesThroughTheLog() async throws {
        let defaults = UserDefaults(suiteName: "settings-roundtrip-\(UUID())")!
        defaults.set("pg13", forKey: "den.maturityCeiling")
        let keychain = Keychain()
        let mine = ParentalControls.hashPIN("1234")
        keychain.values[.parentalPIN] = mine
        let bridge = SettingsLogBridge(defaults: defaults, secure: keychain) { _ in }
        let web = WebSettings(["keys": ["parentalPIN": nil], "prefs": ["den.maturityCeiling": nil]])
        let (tv, onWeb) = (try log("tv01", bridge), try log("web1", web))

        await tv.sync()
        await onWeb.sync()
        #expect(await web.value("keys", "parentalPIN") == .string(mine))
        #expect(await web.value("prefs", "den.maturityCeiling") == .string("pg13"))

        let first = ParentalControls.hashPIN("1111")
        await web.set("keys", "parentalPIN", .string(first))
        await web.set("prefs", "den.maturityCeiling", nil)
        await onWeb.sync()
        await tv.sync()
        #expect(keychain.values[.parentalPIN] == mine && keychain.values[.pendingParentalPIN] == first)
        #expect(defaults.string(forKey: ParentalControls.heldCeilingKey) == "none")
        #expect(defaults.string(forKey: "den.maturityCeiling") == "pg13")
        await onWeb.sync()
        #expect(await web.value("keys", "parentalPIN") == .string(first), "the TV's push didn't undo the change")
        #expect(await web.value("prefs", "den.maturityCeiling") == nil)

        let second = ParentalControls.hashPIN("2222")
        await web.set("keys", "parentalPIN", .string(second))
        await web.set("prefs", "den.maturityCeiling", .string("r"))
        await onWeb.sync()
        await tv.sync()
        #expect(keychain.values[.pendingParentalPIN] == second, "a second change arrives while the first is held")
        #expect(defaults.string(forKey: ParentalControls.heldCeilingKey) == "r")

        await web.set("keys", "parentalPIN", .string(mine))
        await web.set("prefs", "den.maturityCeiling", .string("pg13"))
        await onWeb.sync()
        await tv.sync()
        #expect(keychain.values[.pendingParentalPIN] == nil, "back to the TV's own PIN drops the held change")
        #expect(defaults.object(forKey: ParentalControls.heldCeilingKey) == nil)
    }
}

/// The subtitle choice is two members of one row (den-spec preferences-v1): the language, and the marker that says it
/// was chosen. A profile's TVs carry it through the real log.
extension SettingsLogRoundTripTests {
    private static let language = SubtitlePreferenceContract.preferredLanguageKey
    private static let marker = SubtitlePreferenceContract.explicitPreferenceKey

    private func profileTV(_ device: String, _ defaults: UserDefaults) throws -> LibraryLog {
        try log(device, SettingsLogBridge(defaults: defaults, secure: Keychain(), scope: .profile) { _ in })
    }

    private func choice(in defaults: UserDefaults) -> SubtitlePreferenceChoice {
        ProfilePreferenceStorage.preferences(in: defaults).subtitlePreference
    }

    private func choose(_ choice: SubtitlePreferenceChoice, in defaults: UserDefaults) throws {
        ProfilePreferenceStorage.apply(try SubtitlePreferenceContract.changes(for: choice), to: defaults)
    }

    @Test("a fresh TV takes a subtitle language whose two members were saved apart, and doesn't clear it for the rest")
    func test_freshTVTakesSubtitleChoiceSavedApart() async throws {
        // An older client wrote the language alone; the marker followed in a write of its own.
        try await log("web1", WebSettings(["prefs": [Self.language: .string("en")]])).sync()
        try await log("web2", WebSettings(["prefs": [Self.marker: .bool(true)]])).sync()

        let defaults = UserDefaults(suiteName: "subtitle-roundtrip-\(UUID())")!
        try await profileTV("tv02", defaults).sync()
        #expect(choice(in: defaults) == .language("en"))

        let other = WebSettings(["prefs": [Self.language: nil, Self.marker: nil]])
        try await log("web3", other).sync()
        #expect(await other.value("prefs", Self.language) == .string("en"), "the new TV's own push kept the choice")
        #expect(await other.value("prefs", Self.marker) == .bool(true))
    }

    @Test("Off reaches a TV on Automatic, and Automatic reaches one on Off")
    func test_offAndAutomaticTravel() async throws {
        let (first, second) = (UserDefaults(suiteName: "subtitle-roundtrip-\(UUID())")!,
                               UserDefaults(suiteName: "subtitle-roundtrip-\(UUID())")!)
        let (tvA, tvB) = (try profileTV("tv01", first), try profileTV("tv02", second))
        await tvA.sync()
        await tvB.sync()

        for wanted in [SubtitlePreferenceChoice.off, .automatic, .language("sv"), .off] {
            try choose(wanted, in: first)
            await tvA.sync()
            await tvB.sync()
            #expect(choice(in: second) == wanted)
            await tvA.sync()
            #expect(choice(in: first) == wanted, "the other TV must not send its old choice back")
        }
    }
}
