import DenKit
import Foundation
import Testing
@testable import Den

/// The media servers as the settings bridge hands them to the record log, and how it takes another device's: only
/// after a check against the server, a new host only with its token, a refusal held, a failure to reach it retried.
@MainActor
@Suite("Media servers in the record log")
struct ServerSyncBridgeTests {
    private final class Checks: @unchecked Sendable {
        var checked: [ConnectedServer] = []
        var error: (any Error)?
    }

    private final class Box: @unchecked Sendable { var changed: Set<String> = [] }

    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_789_000_000) }

    private func fixture(_ checks: Checks, _ box: Box = Box(), clock: Clock = Clock()) -> (store: ServerStore, bridge: SettingsLogBridge) {
        let defaults = UserDefaults(suiteName: "server-sync-\(UUID())")!
        let store = ServerStore(defaults: defaults, secure: InMemorySecureStore())
        let bridge = SettingsLogBridge(defaults: defaults, secure: InMemorySecureStore(), servers: store, checkServer: { server in
            checks.checked.append(server)
            if let error = checks.error { throw error }
        }, clock: { clock.now }, onApplied: { box.changed = $0 })
        return (store, bridge)
    }

    private static let jellyfin = ConnectedServer(kind: .jellyfin, url: URL(string: "https://jelly.example")!,
                                                  userID: "u1", token: "tok1")

    @Test("reports each server's URL, the Jellyfin user and the tokens in keys; no server as nil")
    func test_reportsServers() async {
        let (store, bridge) = fixture(Checks())
        store.save(Self.jellyfin)
        let settings = await bridge.settings()
        #expect(settings["servers"] == ["jellyfin": .string("https://jelly.example"), "jellyfin.user": .string("u1"),
                                        "plex": nil])
        #expect(settings["keys"]?["jellyfin"] == .some(.string("tok1")))
        #expect(settings["keys"]?["plex"] == .some(nil))
    }

    @Test("a server with no readable token isn't reported, so it can't look removed")
    func test_unreadableServerUnmanaged() async {
        let defaults = UserDefaults(suiteName: "server-sync-\(UUID())")!
        let secure = InMemorySecureStore()
        ServerStore(defaults: defaults, secure: secure).save(Self.jellyfin)
        secure.set(nil, for: .jellyfinToken)
        let store = ServerStore(defaults: defaults, secure: secure)
        let settings = await SettingsLogBridge(defaults: defaults, secure: InMemorySecureStore(), servers: store) { _ in }.settings()
        #expect(settings["servers"]?.keys.contains("jellyfin") == false)
        #expect(settings["keys"]?.keys.contains("jellyfin") == false)
        #expect(settings["servers"]?.keys.contains("plex") == true)
    }

    @Test("a server from another device is taken only after its check passes; a new token alone is checked too")
    func test_serverAdoptedAfterCheck() async {
        let checks = Checks(), box = Box()
        let (store, bridge) = fixture(checks, box)
        await bridge.apply(["servers": ["jellyfin": .string("https://jelly.example"), "jellyfin.user": .string("u1")],
                            "keys": ["jellyfin": .string("tok1")]])
        #expect(checks.checked == [Self.jellyfin])
        #expect(store.servers == [Self.jellyfin])
        #expect(box.changed == ["jellyfin"])
        #expect(SettingsLogBridge.changeNotice(box.changed) == "Another of your devices changed your Jellyfin server.")

        await bridge.apply(["keys": ["jellyfin": .string("tok2")]])
        #expect(checks.checked.last?.token == "tok2" && checks.checked.last?.url == Self.jellyfin.url)
        #expect(store.servers.first?.token == "tok2")
    }

    @Test("a URL-only change keeps the token on the same host, and needs a new one for another host")
    func test_urlOnlyChange() async {
        let checks = Checks()
        let (store, bridge) = fixture(checks)
        store.save(Self.jellyfin)

        await bridge.apply(["servers": ["jellyfin": .string("https://jelly.example/jellyfin")]])
        #expect(checks.checked.last?.url.absoluteString == "https://jelly.example/jellyfin" && checks.checked.last?.token == "tok1",
                "same scheme, host and port: the stored token is checked with the new path")
        #expect(store.servers.first?.url.path == "/jellyfin")

        for moved in ["https://other.example/jellyfin", "http://jelly.example/jellyfin", "https://jelly.example:8920/jellyfin"] {
            let before = checks.checked.count
            await bridge.apply(["servers": ["jellyfin": .string(moved)]])
            #expect(checks.checked.count == before, "\(moved): the stored token never goes to another origin")
            #expect(store.servers.first?.url.absoluteString == "https://jelly.example/jellyfin")
        }

        await bridge.apply(["servers": ["jellyfin": .string("https://other.example")], "keys": ["jellyfin": .string("tok9")]])
        #expect(checks.checked.last?.url.host == "other.example" && checks.checked.last?.token == "tok9")
        #expect(store.servers.first?.url.host == "other.example")
    }

    @Test("a server URL must be https, or http to a LAN host")
    func test_serverSchemes() async {
        let checks = Checks()
        let (store, bridge) = fixture(checks)
        for refused in ["http://plex.example:32400", "ftp://192.168.1.5", "httpx://192.168.1.5", "file:///etc"] {
            await bridge.apply(["servers": ["plex": .string(refused)], "keys": ["plex": .string("tok")]])
            #expect(checks.checked.isEmpty, "\(refused)")
        }
        await bridge.apply(["servers": ["plex": .string("http://192.168.1.5:32400")], "keys": ["plex": .string("tok")]])
        #expect(checks.checked.map(\.url.host) == ["192.168.1.5"])
        #expect(store.servers.first?.kind == .plex)
    }

    @Test("a refusal (401) is held as refused and not tried again, while its log value keeps going out")
    func test_refusedServerHeld() async {
        let checks = Checks()
        let (store, bridge) = fixture(checks)
        store.save(Self.jellyfin)
        checks.error = JellyfinError.unauthorized

        await bridge.apply(["servers": ["jellyfin": .string("https://other.example")], "keys": ["jellyfin": .string("bad")]])
        #expect(store.servers == [Self.jellyfin], "this TV's server stays")
        #expect(store.held[.jellyfin]?.rejected == true)
        let settings = await bridge.settings()
        #expect(settings["servers"]?["jellyfin"] == .some(.string("https://other.example")), "the log's value goes out")
        #expect(settings["keys"]?["jellyfin"] == .some(.string("bad")))
        await bridge.retryHeldServers()
        #expect(checks.checked.count == 1, "a refusal isn't tried again")
        #expect(AddServerView.heldNote(.jellyfin, store.held[.jellyfin]!).contains("turned down its sign-in"))
    }

    @Test("a check that couldn't reach the server is held and retried once a sync, backing off, never from settings()")
    func test_unreachableServerRetried() async {
        let checks = Checks(), clock = Clock()
        let (store, bridge) = fixture(checks, clock: clock)
        checks.error = URLError(.timedOut)

        await bridge.apply(["servers": ["plex": .string("https://plex.example")], "keys": ["plex": .string("tok")]])
        #expect(store.servers.isEmpty && store.held[.plex]?.rejected == false && store.held[.plex]?.failures == 1)
        #expect(await bridge.settings()["servers"]?["plex"] == .some(.string("https://plex.example")))
        _ = await bridge.settings()
        #expect(checks.checked.count == 1, "reading the settings checks nothing")

        await bridge.retryHeldServers()
        #expect(checks.checked.count == 1, "not before the first minute has passed")
        clock.now += 61
        await bridge.retryHeldServers()
        #expect(checks.checked.count == 2 && store.held[.plex]?.failures == 2)
        clock.now += 61
        await bridge.retryHeldServers()
        #expect(checks.checked.count == 2, "the wait doubles after a second failure")
        clock.now += 60
        checks.error = nil
        await bridge.retryHeldServers()
        #expect(checks.checked.count == 3)
        #expect(store.servers.first?.url.host == "plex.example" && store.held.isEmpty)

        #expect(SettingsLogBridge.retryDelay(afterFailures: 1) == 60 && SettingsLogBridge.retryDelay(afterFailures: 3) == 240)
        #expect(SettingsLogBridge.retryDelay(afterFailures: 30) == 6 * 60 * 60)
        #expect(SettingsLogBridge.isRejection(PlexError.http(403)) && !SettingsLogBridge.isRejection(PlexError.http(500)))
    }

    @Test("a removal arriving for a held kind removes it here too")
    func test_removalForHeldKind() async {
        let checks = Checks()
        let (store, bridge) = fixture(checks)
        store.save(Self.jellyfin)
        checks.error = JellyfinError.unauthorized
        await bridge.apply(["servers": ["jellyfin": .string("https://other.example")], "keys": ["jellyfin": .string("bad")]])
        #expect(store.held[.jellyfin]?.rejected == true)

        await bridge.apply(["servers": ["jellyfin": nil, "jellyfin.user": nil], "keys": ["jellyfin": nil]])
        #expect(store.servers.isEmpty && store.held.isEmpty)
        #expect(await bridge.settings()["servers"]?["jellyfin"] == .some(nil))
    }

    @Test("a removed server is removed without a check; a malformed one is ignored")
    func test_serverRemovalAndMismatch() async {
        let checks = Checks()
        let (store, bridge) = fixture(checks)
        store.save(Self.jellyfin)

        await bridge.apply(["servers": ["plex": .int(1)], "keys": ["plex": .string("tok")]])
        #expect(checks.checked.isEmpty && !store.servers.contains { $0.kind == .plex }, "a type mismatch is ignored")
        await bridge.apply(["servers": ["plex": .string("https://plex.example")]])
        #expect(checks.checked.isEmpty && !store.servers.contains { $0.kind == .plex }, "no token, nothing to check")

        await bridge.apply(["servers": ["jellyfin": nil, "jellyfin.user": nil], "keys": ["jellyfin": nil]])
        #expect(checks.checked.isEmpty)
        #expect(store.servers.isEmpty)
    }

    @Test("server replacement, removal, and held-state refusal stay incomplete and retry coherently")
    func test_serverSecureRefusalsRemainRetryable() async {
        let defaults = UserDefaults(suiteName: "server-sync-persistence-\(UUID())")!
        let secure = ControlledSecureStore()
        let store = ServerStore(defaults: defaults, secure: secure)
        #expect(store.save(Self.jellyfin))
        var bridge = SettingsLogBridge(
            defaults: defaults, secure: secure, servers: store, checkServer: { _ in }, onApplied: { _ in }
        )
        let replacement: [String: [String: ConfigValue?]] = [
            "servers": ["jellyfin": .string("https://new.example"), "jellyfin.user": .string("u2")],
            "keys": ["jellyfin": .string("tok2")],
        ]

        secure.refuseNext(.jellyfinToken)
        #expect(!(await bridge.applyDurably(replacement, stamps: [:])))
        #expect(store.servers == [Self.jellyfin])
        #expect(await bridge.applyDurably(replacement, stamps: [:]))
        #expect(ServerStore(defaults: defaults, secure: secure).servers.first?.url.host == "new.example")

        let removal: [String: [String: ConfigValue?]] = [
            "servers": ["jellyfin": nil, "jellyfin.user": nil], "keys": ["jellyfin": nil],
        ]
        secure.refuseNext(.jellyfinToken)
        #expect(!(await bridge.applyDurably(removal, stamps: [:])))
        #expect(store.servers.first?.url.host == "new.example")
        #expect(await bridge.applyDurably(removal, stamps: [:]))
        #expect(ServerStore(defaults: defaults, secure: secure).servers.isEmpty)

        let heldDefaults = UserDefaults(suiteName: "server-sync-held-persistence-\(UUID())")!
        let heldSecure = ControlledSecureStore()
        let heldStore = ServerStore(defaults: heldDefaults, secure: heldSecure)
        bridge = SettingsLogBridge(
            defaults: heldDefaults, secure: heldSecure, servers: heldStore,
            checkServer: { _ in throw JellyfinError.unauthorized }, onApplied: { _ in }
        )
        heldSecure.refuseNext(.heldServers)
        #expect(!(await bridge.applyDurably(replacement, stamps: [:])))
        #expect(heldStore.held.isEmpty)
        #expect(await bridge.applyDurably(replacement, stamps: [:]))
        #expect(ServerStore(defaults: heldDefaults, secure: heldSecure).held[.jellyfin]?.rejected == true)
    }
}
