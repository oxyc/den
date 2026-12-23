@testable import Den
import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing

@Suite("Mobile local add-on storage")
struct MobileLocalAddonStoreTests {
    private let manifest = #"["https://token@example.test/manifest.json"]"#

    private func install(_ raw: String, in store: MobileLocalAddonStore,
                         health: MobileLocalAddonStore.ManifestHealth = .ready) async
        -> MobileLocalAddonStore.InstallResult {
        await store.install(raw, inspect: { _ in health }, isCurrent: { true })
    }

    private func displayed(_ store: MobileLocalAddonStore,
                           health: MobileLocalAddonStore.ManifestHealth = .ready) async
        -> [MobileLocalAddonStore.DisplayManifest]? {
        await store.displayed { _ in health }
    }

    @MainActor
    private func relaunch(_ fixture: MobileCommandFixture, secure: any SecureStore) async -> MobileAppState {
        let state = MobileAppState(
            secure: secure, http: fixture.edge,
            edgeURL: URL(string: "https://command-relaunch.test")!,
            addonHTTP: MobileLocalValidManifestHTTP(),
            localLibraryDirectory: fixture.localDirectory,
            pairedLibraryRootDirectory: fixture.pairedRoot
        )
        await state.start()
        return state
    }

    @Test("uses the device-only mobile key")
    func deviceOnlyKey() async throws {
        #expect(SecretKey.mobileLocalAddonManifestURLs.isDeviceOnly)
        let secure = InMemorySecureStore()
        let store = MobileLocalAddonStore(secure: secure)

        #expect(await install("https://token@example.test/manifest.json", in: store).isInstalled)
        let stored = try #require(secure.string(for: .mobileLocalAddonManifestURLs))
        #expect(try JSONDecoder().decode([String].self, from: Data(stored.utf8)) == [
            "https://token@example.test/manifest.json",
        ])
        #expect(secure.string(for: .addonManifestURLs) == nil)
    }

    @Test("never imports or removes the tvOS add-on key")
    func ignoresTVKey() async throws {
        let secure = InMemorySecureStore([.addonManifestURLs: manifest])
        let store = MobileLocalAddonStore(secure: secure)

        let shown = try #require(await displayed(store))
        #expect(shown.isEmpty)
        #expect(secure.string(for: .mobileLocalAddonManifestURLs) == nil)
        #expect(secure.string(for: .addonManifestURLs) == manifest)
    }

    @Test("a malformed tvOS item cannot make mobile storage unavailable")
    func malformedTVItemIsIgnored() async {
        let secure = InMemorySecureStore([.addonManifestURLs: "not json"])
        let store = MobileLocalAddonStore(secure: secure)

        #expect(await displayed(store) == [])
        #expect(secure.string(for: .addonManifestURLs) == "not json")
        #expect(secure.string(for: .mobileLocalAddonManifestURLs) == nil)
    }

    @Test("mobile changes leave an existing tvOS capability untouched")
    func mobileAndTVKeysStayIndependent() async throws {
        let mobile = #"["https://mobile@example.test/manifest.json"]"#
        let secure = InMemorySecureStore([.addonManifestURLs: manifest, .mobileLocalAddonManifestURLs: mobile])
        let store = MobileLocalAddonStore(secure: secure)

        let shown = try #require(await displayed(store))
        #expect(shown.map(\.host) == ["example.test"])
        #expect(await store.remove(shown[0].id))
        #expect(secure.string(for: .mobileLocalAddonManifestURLs) == "[]")
        #expect(secure.string(for: .addonManifestURLs) == manifest)
    }

    @Test("cache authority uses stable hashes of the exact local install URLs")
    func availabilityAuthority() async throws {
        let secure = InMemorySecureStore()
        let store = MobileLocalAddonStore(secure: secure)
        #expect(store.authorityIDs() == [])

        #expect(await install("https://token-a@example.test/manifest.json", in: store).isInstalled)
        let first = try #require(store.authorityIDs())
        #expect(first.count == 1)
        #expect(!first[0].contains("token-a"))
        #expect(MobileLocalAddonStore(secure: secure).authorityIDs() == first, "the authority survives relaunch")

        #expect(await install("https://token-b@example.test/manifest.json", in: store).isInstalled)
        #expect(store.authorityIDs() != first)
    }

    @Test("retired and failed manifests are semantic and never persisted as installed")
    func refusedHealth() async {
        let secure = InMemorySecureStore()
        let store = MobileLocalAddonStore(secure: secure)

        #expect(await install("https://old.example/manifest.json", in: store, health: .retired) == .retired)
        #expect(await install("https://bad.example/manifest.json", in: store, health: .invalid) == .invalidManifest)
        #expect(await install("https://down.example/manifest.json", in: store, health: .unavailable) == .unavailable)
        #expect(store.authorityIDs() == [])
    }

    @Test("a held health answer cannot publish or install after local authority changes")
    func healthIsFenced() async throws {
        let secure = InMemorySecureStore()
        let store = MobileLocalAddonStore(secure: secure)
        let gate = MobileLocalAddonHealthGate()
        let held = Task {
            await store.install(
                "https://held.example/private/manifest.json",
                inspect: { _ in await gate.inspect() },
                isCurrent: { true }
            )
        }
        await gate.waitUntilEntered()
        #expect(await install("https://new.example/manifest.json", in: store).isInstalled)
        await gate.release()

        #expect(await held.value == .superseded)
        let shown = try #require(await displayed(store))
        #expect(shown.map(\.host) == ["new.example"])
        #expect(!String(reflecting: shown).contains("private"))
    }

    @Test("removal during a held health read prevents stale row publication")
    func heldDisplayIsFenced() async throws {
        let store = MobileLocalAddonStore(secure: InMemorySecureStore())
        #expect(await install("https://old.example/private/manifest.json", in: store).isInstalled)
        let seeded = try #require((await displayed(store))?.first)
        let gate = MobileLocalAddonHealthGate()
        let held = Task { await store.displayed { _ in await gate.inspect() } }
        await gate.waitUntilEntered()

        #expect(await store.remove(seeded.id))
        await gate.release()

        #expect(await held.value == nil)
        #expect(await displayed(store) == [])
    }

    @Test("retired recovery copy and browser handoff are localized without carrying a manifest")
    func retiredPresentation() {
        let handoff = DenWeb.settings(LocalAddonManagementHandoff.section, origin: URL(string: "https://d.den.example"))
        #expect(handoff?.absoluteString == "https://d.den.example/settings#connections")
        #expect(LocalAddonManagementHandoff.url == DenWeb.settings(LocalAddonManagementHandoff.section))
        #expect(LocalAddonManagementHandoff.url?.absoluteString.contains("manifest") != true)
        let keys = [
            "Add-ons are unavailable because the library or Keychain authority changed.",
            "Den couldn’t check that manifest. Check the connection and try again.",
            "Den couldn’t check this saved manifest.",
            "Den couldn’t remove that saved add-on. Try again.",
            "Den Web can help you add a current Den Hearth manifest. This phone keeps each saved address until you remove it.",
            "Open add-on settings on the web",
            "Saved add-ons",
            "That address did not return a valid add-on manifest.",
            "That manifest address is already saved.",
            "That manifest address is invalid.",
            "This Den add-on is no longer supported.",
            "This Den add-on is no longer supported. Add a current Den Hearth manifest instead.",
            "This saved address did not return a valid add-on manifest.",
            "The library changed before Den could finish. Return to the local library and review saved add-ons.",
        ]
        for key in keys {
            #expect(MobileLocalization.string(key, locale: Locale(identifier: "es")) != key)
            #expect(MobileLocalization.string(key, locale: Locale(identifier: "sv")) != key)
        }
    }

    @Test("a local-to-household replacement rolls back a held install receipt")
    @MainActor
    func stateInstallAuthorityRollback() async throws {
        let fixture = try await MobileCommandFixture.open(addonHTTP: MobileLocalValidManifestHTTP())
        defer { fixture.close() }
        fixture.state.continueLocally()
        for _ in 0..<200 where fixture.state.playbackSourceAuthority == .unavailable { await Task.yield() }
        try #require(fixture.state.playbackSourceAuthority != .unavailable)
        let gate = MobileLocalAddonMutationGate()
        fixture.state.testingLocalAddonDidMutate = { await gate.hold() }
        let installing = Task { await fixture.state.installLocalAddon("https://local.example/secret/manifest.json") }
        await gate.waitUntilEntered()

        fixture.state.useHouseholdLibrary()
        await gate.release()

        #expect(!(await installing.value))
        let stored = try #require(fixture.secure.string(for: .mobileLocalAddonManifestURLs))
        #expect(try JSONDecoder().decode([String].self, from: Data(stored.utf8)).isEmpty)
    }

    @Test("a local-to-household replacement rolls back a held removal receipt")
    @MainActor
    func stateRemovalAuthorityRollback() async throws {
        let fixture = try await MobileCommandFixture.open(addonHTTP: MobileLocalValidManifestHTTP())
        defer { fixture.close() }
        fixture.state.continueLocally()
        for _ in 0..<200 where fixture.state.playbackSourceAuthority == .unavailable { await Task.yield() }
        try #require(fixture.state.playbackSourceAuthority != .unavailable)
        #expect(await fixture.state.installLocalAddon("https://local.example/secret/manifest.json"))
        let installed = try #require((await fixture.state.localAddonManifests())?.first)
        let gate = MobileLocalAddonMutationGate()
        fixture.state.testingLocalAddonDidMutate = { await gate.hold() }
        let removing = Task { await fixture.state.removeLocalAddon(installed.id) }
        await gate.waitUntilEntered()

        fixture.state.useHouseholdLibrary()
        await gate.release()

        #expect(!(await removing.value))
        let stored = try #require(fixture.secure.string(for: .mobileLocalAddonManifestURLs))
        #expect(try JSONDecoder().decode([String].self, from: Data(stored.utf8)) == [
            "https://local.example/secret/manifest.json",
        ])
    }

    @Test("explicit retry bypasses negative cache and stable missing manifests are invalid")
    func healthRetrySemantics() async throws {
        let recovering = MobileLocalManifestHealthHTTP(statuses: [503, 200])
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: recovering, manifestHTTP: recovering
        )
        let url = try #require(URL(string: "https://recovering.example/manifest.json"))
        #expect(await bridge.localManifestHealth(url) == .unavailable)
        #expect(await bridge.localManifestHealth(url) == .unavailable)
        #expect(await recovering.count == 1, "ordinary repaint must reuse the short negative cache")
        #expect(await bridge.localManifestHealth(url, refresh: true) == .ready)
        #expect(await recovering.count == 2, "explicit Retry must perform one fresh manifest read")

        for status in [404, 410] {
            let missing = MobileLocalManifestHealthHTTP(statuses: [status])
            let missingBridge = MobileAddonCapabilityBridge(
                approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
                http: missing, manifestHTTP: missing
            )
            #expect(await missingBridge.localManifestHealth(url) == .invalid)
        }

        let tooEarly = MobileLocalManifestHealthHTTP(statuses: [425])
        let tooEarlyBridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: tooEarly, manifestHTTP: tooEarly
        )
        #expect(await tooEarlyBridge.localManifestHealth(url) == .unavailable)
    }

    @Test("failed install compensation stays truthful and leaves explicit local recovery")
    @MainActor
    func installRollbackFailure() async throws {
        let secure = MobileLocalRollbackFailingSecureStore()
        let fixture = try await MobileCommandFixture.open(
            addonHTTP: MobileLocalValidManifestHTTP(), secure: secure
        )
        defer { fixture.close() }
        fixture.state.continueLocally()
        for _ in 0..<200 where fixture.state.playbackSourceAuthority == .unavailable { await Task.yield() }
        let originalLocalAuthority = fixture.state.playbackSourceAuthority
        try #require(originalLocalAuthority != .unavailable)
        let originalAvailabilityAuthority = fixture.state.testingLocalAddonAvailabilityAuthority
        let gate = MobileLocalAddonMutationGate()
        fixture.state.testingLocalAddonDidMutate = { await gate.hold() }
        let installing = Task {
            await fixture.state.installLocalAddonResult("https://local.example/held-install/manifest.json")
        }
        await gate.waitUntilEntered()
        secure.failNextMobileRollback()
        fixture.state.useHouseholdLibrary()
        await gate.release()

        #expect(await installing.value == .rollbackFailed)
        let stored = try #require(secure.string(for: .mobileLocalAddonManifestURLs))
        #expect(try JSONDecoder().decode([String].self, from: Data(stored.utf8)) == [
            "https://local.example/held-install/manifest.json",
        ])

        fixture.state.continueLocally()
        for _ in 0..<200 where fixture.state.playbackSourceAuthority == .unavailable { await Task.yield() }
        #expect(fixture.state.playbackSourceAuthority != originalLocalAuthority,
                "failed compensation must rotate the local source/cache authority before return")
        let returnedAvailabilityAuthority = fixture.state.testingLocalAddonAvailabilityAuthority
        #expect(returnedAvailabilityAuthority != originalAvailabilityAuthority)
        let returned = try #require(await fixture.state.localAddonManifests(refresh: true))
        #expect(returned.map(\.host) == ["local.example"])

        fixture.close()
        let relaunched = await relaunch(fixture, secure: secure)
        defer { relaunched.pairedLibrarySession?.deactivate() }
        relaunched.continueLocally()
        for _ in 0..<200 where relaunched.playbackSourceAuthority == .unavailable { await Task.yield() }
        #expect(relaunched.testingLocalAddonAvailabilityAuthority == returnedAvailabilityAuthority,
                "relaunch must reconstruct the exact durable availability fence")
        let relaunchedManifests = try #require(await relaunched.localAddonManifests(refresh: true))
        #expect(relaunchedManifests.map(\.host) == ["local.example"],
                "relaunch must derive local capability from the uncompensated durable install")
    }

    @Test("failed removal compensation stays truthful and leaves explicit local recovery")
    @MainActor
    func removalRollbackFailure() async throws {
        let secure = MobileLocalRollbackFailingSecureStore()
        let fixture = try await MobileCommandFixture.open(
            addonHTTP: MobileLocalValidManifestHTTP(), secure: secure
        )
        defer { fixture.close() }
        fixture.state.continueLocally()
        for _ in 0..<200 where fixture.state.playbackSourceAuthority == .unavailable { await Task.yield() }
        try #require(fixture.state.playbackSourceAuthority != .unavailable)
        #expect(await fixture.state.installLocalAddon("https://local.example/held-remove/manifest.json"))
        let installed = try #require((await fixture.state.localAddonManifests())?.first)
        let installedLocalAuthority = fixture.state.playbackSourceAuthority
        let installedAvailabilityAuthority = fixture.state.testingLocalAddonAvailabilityAuthority
        let gate = MobileLocalAddonMutationGate()
        fixture.state.testingLocalAddonDidMutate = { await gate.hold() }
        let removing = Task { await fixture.state.removeLocalAddonResult(installed.id) }
        await gate.waitUntilEntered()
        secure.failNextMobileRollback()
        fixture.state.useHouseholdLibrary()
        await gate.release()

        #expect(await removing.value == .rollbackFailed)
        let stored = try #require(secure.string(for: .mobileLocalAddonManifestURLs))
        #expect(try JSONDecoder().decode([String].self, from: Data(stored.utf8)).isEmpty)

        fixture.state.continueLocally()
        for _ in 0..<200 where fixture.state.playbackSourceAuthority == .unavailable { await Task.yield() }
        #expect(fixture.state.playbackSourceAuthority != installedLocalAuthority,
                "failed compensation must retire the installed local source/cache authority")
        let removedAvailabilityAuthority = fixture.state.testingLocalAddonAvailabilityAuthority
        #expect(removedAvailabilityAuthority != installedAvailabilityAuthority)
        #expect(await fixture.state.localAddonManifests(refresh: true) == [])

        fixture.close()
        let relaunched = await relaunch(fixture, secure: secure)
        defer { relaunched.pairedLibrarySession?.deactivate() }
        relaunched.continueLocally()
        for _ in 0..<200 where relaunched.playbackSourceAuthority == .unavailable { await Task.yield() }
        #expect(relaunched.testingLocalAddonAvailabilityAuthority == removedAvailabilityAuthority,
                "relaunch must reconstruct the exact durable availability fence")
        #expect(await relaunched.localAddonManifests(refresh: true) == [],
                "relaunch must derive local capability from the uncompensated durable removal")
    }
}

private actor MobileLocalAddonHealthGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    func inspect() async -> MobileLocalAddonStore.ManifestHealth {
        entered = true
        await withCheckedContinuation { continuation = $0 }
        return .ready
    }

    func waitUntilEntered() async {
        while !entered { await Task.yield() }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor MobileLocalAddonMutationGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilEntered() async {
        while !entered { await Task.yield() }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private struct MobileLocalValidManifestHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(#"{"id":"org.den.local-test","resources":["stream"]}"#.utf8), response)
    }
}

private actor MobileLocalManifestHealthHTTP: HTTPClient {
    private var statuses: [Int]
    private(set) var count = 0

    init(statuses: [Int]) { self.statuses = statuses }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        count += 1
        let status = statuses.isEmpty ? 500 : statuses.removeFirst()
        let body = status == 200
            ? #"{"id":"org.den.recovered","resources":["stream"]}"#
            : "{}"
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(body.utf8), response)
    }
}

private final class MobileLocalRollbackFailingSecureStore: SecureStore, @unchecked Sendable {
    private let base = InMemorySecureStore()
    private let failMobileRollback = Mutex(false)

    var coordinationNamespace: String { base.coordinationNamespace }

    func failNextMobileRollback() {
        failMobileRollback.withLock { $0 = true }
    }

    func string(for key: SecretKey) -> String? { base.string(for: key) }
    func read(_ key: SecretKey) -> SecureRead { base.read(key) }

    func set(_ value: String?, for key: SecretKey) -> Bool {
        base.set(value, for: key)
    }

    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert {
        base.insertIfMissing(value, for: key)
    }

    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace {
        let refuses = failMobileRollback.withLock { pending in
            guard key == .mobileLocalAddonManifestURLs, pending else { return false }
            pending = false
            return true
        }
        return refuses ? .failed : base.replace(value, replacing: expected, for: key)
    }

    func remove(replacing expected: String, for key: SecretKey) -> SecureRemove {
        base.remove(replacing: expected, for: key)
    }

    func removeAll() { base.removeAll() }
}
