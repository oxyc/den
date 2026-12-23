import CryptoKit
import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@MainActor
@Suite("Authenticated control observation")
struct AuthenticatedControlObservationTests {
    private let key = Data(repeating: 0x42, count: 32)
    private let edgeURL = URL(string: "https://edge.test/runtime")!

    @Test("a fresh setting distinguishes value, absence, and an unreadable exact row")
    func settingStates() async throws {
        let edge = RuntimeEdge(existing: true)
        let sync = try runtime(edge)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 3, count: 16))
        let pinRowKey = try injectSetting(group: "keys", key: "parentalPIN", value: .string(stored), into: edge)
        _ = await sync.sync()
        #expect(await observation(sync)?.setting == .value(.string(stored)))

        edge.inject(k: pinRowKey, v: "unreadable")
        _ = await sync.sync()
        #expect(await observation(sync)?.setting == .unavailable,
                "a blocked replacement must win over the stale readable row")

        let absent = try runtime(RuntimeEdge(existing: true), device: "0000000000000002")
        _ = await absent.sync()
        #expect(await observation(absent)?.setting == .absent)
    }

    @Test("a restored PIN is unavailable offline or after only a partial pull")
    func staleSetting() async throws {
        let edge = RuntimeEdge(existing: true)
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 5, count: 16))
        try injectSetting(group: "keys", key: "parentalPIN", value: .string(stored), into: edge)
        var sync: RemoteLibrarySync? = try runtime(edge, path: path)
        _ = await sync?.sync()
        let fresh: AuthenticatedLibraryControlObservation? = if let sync { await observation(sync) } else { nil }
        #expect(fresh?.setting == .value(.string(stored)))
        sync?.setActive(false)
        sync = nil

        edge.setOffline(true)
        let offline = try runtime(edge, path: path)
        _ = await offline.sync()
        #expect(await observation(offline) == nil)

        edge.setOffline(false)
        try injectSetting(group: "prefs", key: "one", value: .int(1), into: edge)
        try injectSetting(group: "trust", key: "two", value: .int(2), into: edge)
        edge.failChanges(afterSuccessful: 1, pageSize: 1)
        let partial = try runtime(edge, path: path)
        _ = await partial.sync()
        #expect(await observation(partial) == nil)
    }

    @Test("a generation replacement requires confirmation and drops the stale PIN")
    func generationReplacement() async throws {
        let edge = RuntimeEdge(existing: true)
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 6, count: 16))
        try injectSetting(group: "keys", key: "parentalPIN", value: .string(stored), into: edge)
        let sync = try runtime(edge, path: path)
        _ = await sync.sync()

        edge.replaceGeneration(with: "gen2")
        _ = await sync.sync()
        #expect(await observation(sync) == nil)
        _ = await sync.sync()
        #expect(await observation(sync)?.setting == .absent)
    }

    @Test("busy, cancellation, and deactivation revoke a previously fresh setting")
    func interruptedPasses() async throws {
        let gate = RequestGate()
        await gate.arm(after: 1)
        let edge = RuntimeEdge(existing: true, gate: gate)
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 7, count: 16))
        try injectSetting(group: "keys", key: "parentalPIN", value: .string(stored), into: edge)
        let sync = try runtime(edge)
        _ = await sync.sync()
        #expect(await observation(sync)?.setting == .value(.string(stored)))

        let completing = Task { await sync.sync() }
        await gate.waitUntilEntered()
        #expect(await sync.sync() == .busy)
        #expect(await observation(sync) == nil)
        await gate.release()
        #expect(await completing.value == .completed(changed: 0))
        #expect(await observation(sync) == nil,
                "a pass superseded by a busy attempt cannot republish authenticated evidence")

        await gate.arm()
        let cancelled = Task { await sync.sync() }
        await gate.waitUntilEntered()
        cancelled.cancel()
        await gate.release()
        #expect(await cancelled.value == .inactive)
        #expect(await observation(sync) == nil)

        await gate.arm()
        let deactivated = Task { await sync.sync() }
        await gate.waitUntilEntered()
        sync.setActive(false)
        await gate.release()
        #expect(await deactivated.value == .inactive)
        #expect(await observation(sync) == nil)
    }

    private func runtime(_ edge: RuntimeEdge, path: String = ":memory:",
                         device: String = "0000000000000001") throws -> RemoteLibrarySync {
        try RemoteLibrarySync(
            library: LibraryModel(store: InMemoryLibraryStore()), http: edge, edgeURL: edgeURL,
            libraryKey: key, deviceIdentity: { .init(id: device) }, statePath: path
        )
    }

    private func observation(_ sync: RemoteLibrarySync) async -> AuthenticatedLibraryControlObservation? {
        await sync.authenticatedControlObservation(group: "keys", key: "parentalPIN")
    }

    private func temporaryPath() -> String {
        FileManager.default.temporaryDirectory.appending(path: "control-observation-\(UUID()).sqlite").path
    }

    @discardableResult
    private func injectSetting(group: String, key name: String, value: ConfigValue,
                               into edge: RuntimeEdge) throws -> String {
        let row = SettingsRow(name: group, managed: [name: value], device: "00000000000000ff",
                              known: nil, now: Date(timeIntervalSince1970: 1))
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: key))
        let sealed = try LibraryWire.seal(.settings(row), keys: keys)
        edge.inject(k: sealed.k, v: sealed.v)
        return sealed.k
    }
}

actor RequestGate {
    private var entered = false
    private var armed = true
    private var skips = 0
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        guard armed else { return }
        if skips > 0 {
            skips -= 1
            return
        }
        armed = false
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

    func arm(after skips: Int = 0) {
        entered = false
        armed = true
        self.skips = skips
    }
}
