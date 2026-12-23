@testable import DenLibraryClient
import DenKit
import Foundation
import Testing

@Suite("Paired addon approval store")
struct PairedAddonApprovalStoreTests {
    private let addon = "https://plugin.example/private-token/manifest.json"

    @Test("an authenticated household plugin is installed automatically")
    func automaticApproval() async throws {
        let secure = InMemorySecureStore()
        let store = PairedAddonApprovalStore(secure: secure)
        await store.reconcile([addon])

        #expect(await store.snapshot()?.pending.isEmpty == true)
        #expect(await approved(store) == [addon])

        let reopened = PairedAddonApprovalStore(secure: secure)
        await reopened.reconcile([addon])
        #expect(await approved(reopened) == [addon])
    }

    @Test("withdrawal revokes approval and a later authenticated add reinstalls")
    func revocationAndReoffer() async throws {
        let store = PairedAddonApprovalStore(secure: InMemorySecureStore())
        await store.reconcile([addon])
        #expect(await approved(store) == [addon])

        await store.reconcile([])
        #expect(await approved(store).isEmpty)
        await store.reconcile([addon])
        #expect(await approved(store) == [addon])
        #expect(await store.snapshot()?.pending.isEmpty == true)
    }

    @Test("installed projection is display-safe and local removal stays declined")
    func displaySafeRemoval() async throws {
        let store = PairedAddonApprovalStore(secure: InMemorySecureStore())
        await store.reconcile([addon])
        let installed = try #require(await store.snapshot()?.installed.first)
        #expect(installed.host == "plugin.example")
        #expect(!installed.id.contains("private-token"))
        #expect(await store.revoke(installed.id))
        #expect(await store.snapshot()?.installed.isEmpty == true)

        await store.reconcile([addon])
        #expect(await store.snapshot()?.pending.isEmpty == true,
                "an offered plugin removed on this device must not silently reinstall")
        #expect(await approved(store).isEmpty)
    }

    @Test("unreadable secure state never lends a capability")
    func unreadableFailsClosed() async {
        let store = PairedAddonApprovalStore(secure: UnreadableAddonSecureStore())
        await store.reconcile([addon])
        #expect(await store.snapshot() == nil)
        let value: Int? = await store.perform { _ in 1 }
        #expect(value == nil)
    }

    @Test("a partial pull cannot publish plugin offers or capabilities")
    func reachedHeadGate() async {
        let approvals = PairedAddonApprovalStore(secure: InMemorySecureStore())
        let settings = PairedHouseholdSettings(
            devices: LibraryDeviceSettings(identity: .init(id: "mobile"), name: "Phone"),
            addons: approvals
        )
        await settings.hydrateSettings(["plugins": [addon: .bool(true)]])
        #expect(await approvals.snapshot() == nil)
        await settings.pulled(reachedHead: false, held: [:])
        #expect(await approvals.snapshot() == nil)

        await settings.hydrateSettings(["plugins": [addon: .bool(true)]])
        await settings.pulled(reachedHead: true, held: [:])
        #expect(await approvals.snapshot()?.pending.isEmpty == true)
        #expect(await approvals.snapshot()?.installed.count == 1)
    }

    @Test("profile invalidation discards an in-flight capability result")
    func invalidationFencesInFlightWork() async throws {
        let store = PairedAddonApprovalStore(secure: InMemorySecureStore())
        await store.reconcile([addon])
        let gate = AddonApprovalGate()
        let work = Task { await store.perform { _ in await gate.wait(); return "resolved" } }
        await gate.waitUntilEntered()
        store.invalidate()
        await gate.release()
        #expect(await work.value == nil)
    }

    @Test("dataset capability requires an exact fresh 32-byte trust pin")
    func trustedDatasetCapability() async throws {
        let store = PairedAddonApprovalStore(secure: InMemorySecureStore())
        let key = Data(repeating: 7, count: 32)
        await store.reconcile([addon], trustedKeys: [addon: key])
        let providers = await store.performTrustedDatasets { providers in
            providers.map { ($0.manifest.absoluteString, $0.publicKey) }
        }
        #expect(providers?.count == 1)
        #expect(providers?.first?.0 == addon)
        #expect(providers?.first?.1 == key)

        await store.reconcile([addon], trustedKeys: ["https://other.example/manifest.json": key])
        #expect(await store.performTrustedDatasets { $0.count } == 0)
    }

    private func approved(_ store: PairedAddonApprovalStore) async -> [String] {
        await store.perform { $0.map(\.absoluteString) } ?? []
    }
}

private actor AddonApprovalGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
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

private final class UnreadableAddonSecureStore: SecureStore, @unchecked Sendable {
    func string(for key: SecretKey) -> String? { nil }
    func read(_ key: SecretKey) -> SecureRead { .failed }
    func set(_ value: String?, for key: SecretKey) -> Bool { false }
    func removeAll() {}
}
