import CryptoKit
import DenKit
import Foundation

/// The local-only mobile library's add-on capabilities. Install URLs remain in this installation's device-only
/// Keychain item and are lent only to the resolver; SwiftUI gets opaque ids and hosts. The tvOS add-on key is a
/// separate per-TV approval capability and must never be read, migrated, or deleted here.
actor MobileLocalAddonStore {
    enum ManifestHealth: Sendable, Equatable {
        case ready
        case retired
        case invalid
        case unavailable
    }

    struct DisplayManifest: Sendable, Equatable, Identifiable {
        let id: String
        let host: String
        let health: ManifestHealth
    }

    struct MutationReceipt: Sendable, Equatable {
        fileprivate let before: [URL]
        fileprivate let after: [URL]
    }

    enum InstallResult: Sendable, Equatable {
        case installed(MutationReceipt)
        case invalidAddress
        case duplicate
        case retired
        case invalidManifest
        case unavailable
        case superseded
        case rollbackFailed

        var isInstalled: Bool {
            if case .installed = self { return true }
            return false
        }
    }

    enum RemovalResult: Sendable, Equatable {
        case removed
        case notFound
        case superseded
        case unavailable
        case rollbackFailed
    }

    enum RollbackResult: Sendable, Equatable {
        case restored
        case superseded
        case unavailable
    }

    private nonisolated let secure: any SecureStore

    init(secure: any SecureStore) { self.secure = secure }

    func displayed(inspect: @escaping @Sendable (URL) async -> ManifestHealth) async -> [DisplayManifest]? {
        guard let held = read() else { return nil }
        // Settings is the only trigger. Resolve once per saved row through the playback registry. Independent
        // providers overlap instead of stacking transport timeouts; there is no eager launch fan-out or polling.
        let health = await withTaskGroup(of: (Int, ManifestHealth).self) { group in
            for (index, url) in held.enumerated() {
                group.addTask { (index, await inspect(url)) }
            }
            var result = [ManifestHealth?](repeating: nil, count: held.count)
            for await (index, value) in group { result[index] = value }
            return result
        }
        guard !Task.isCancelled, read() == held else { return nil }
        return zip(held, health).compactMap { url, value in
            value.map { DisplayManifest(id: Self.id(url), host: url.host ?? "Private add-on", health: $0) }
        }
    }

    /// Stable hashes of the exact credential-bearing install URLs. Safe to use synchronously in a cache-authority
    /// digest; the URLs themselves never leave this capability store.
    nonisolated func authorityIDs() -> [String]? {
        read()?.map(Self.id).sorted()
    }

    func install(
        _ raw: String,
        inspect: @Sendable (URL) async -> ManifestHealth,
        isCurrent: @Sendable () async -> Bool
    ) async -> InstallResult {
        guard let url = URL(string: raw), AddonClient.acceptsAddonURL(url) else { return .invalidAddress }
        guard let held = read() else { return .unavailable }
        guard !held.contains(url) else { return .duplicate }
        let health = await inspect(url)
        guard !Task.isCancelled, await isCurrent(), read() == held else { return .superseded }
        switch health {
        case .retired: return .retired
        case .invalid: return .invalidManifest
        case .unavailable: return .unavailable
        case .ready:
            var urls = held
            urls.append(url)
            return write(urls) ? .installed(MutationReceipt(before: held, after: urls)) : .unavailable
        }
    }

    @discardableResult
    func remove(_ id: String) -> Bool {
        removeWithReceipt(id) != nil
    }

    func removeWithReceipt(_ id: String) -> MutationReceipt? {
        guard var urls = read(), let index = urls.firstIndex(where: { Self.id($0) == id }) else { return nil }
        let before = urls
        urls.remove(at: index)
        return write(urls) ? MutationReceipt(before: before, after: urls) : nil
    }

    /// Undo only the exact mutation represented by `receipt`; never clobber a newer local-store decision.
    func rollback(_ receipt: MutationReceipt) -> RollbackResult {
        guard let before = Self.encode(receipt.before), let after = Self.encode(receipt.after) else {
            return .unavailable
        }
        return switch secure.replace(before, replacing: after, for: .mobileLocalAddonManifestURLs) {
        case .replaced, .alreadyPresent: .restored
        case .mismatch: .superseded
        case .failed: .unavailable
        }
    }

    func perform<T: Sendable>(_ operation: @Sendable ([URL]) async -> T) async -> T? {
        guard let held = read() else { return nil }
        let result = await operation(held)
        guard !Task.isCancelled, read() == held else { return nil }
        return result
    }

    private nonisolated func read() -> [URL]? {
        switch secure.read(.mobileLocalAddonManifestURLs) {
        case .value(let json): Self.decode(json)
        case .missing: []
        case .failed: nil
        }
    }

    private func write(_ urls: [URL]) -> Bool {
        guard let encoded = Self.encode(urls) else { return false }
        return secure.set(encoded, for: .mobileLocalAddonManifestURLs)
    }

    private static func encode(_ urls: [URL]) -> String? {
        guard let data = try? JSONEncoder().encode(urls.map(\.absoluteString)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decode(_ json: String) -> [URL]? {
        guard let raw = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else { return nil }
        let urls = raw.compactMap(URL.init(string:)).filter(AddonClient.acceptsAddonURL)
        return urls.count == raw.count ? urls : nil
    }

    private static func id(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
final class LocalMobilePlaybackSourceResolver: MobilePlaybackSourceResolving {
    private let store: MobileLocalAddonStore
    private let bridge: MobileAddonCapabilityBridge
    private let idSource: any ExternalIDSource
    private let currentAuthority: @MainActor () -> MobilePlaybackSourceAuthority
    private var request: MobilePlaybackSourceRequest?
    private var batch: MobileAddonCapabilityBridge.Batch?
    private var generation: UInt64 = 0

    init(store: MobileLocalAddonStore, bridge: MobileAddonCapabilityBridge,
         idSource: any ExternalIDSource,
         currentAuthority: @escaping @MainActor () -> MobilePlaybackSourceAuthority = { .unscoped }) {
        self.store = store
        self.bridge = bridge
        self.idSource = idSource
        self.currentAuthority = currentAuthority
    }

    // Each AddonResolver outcome is a distinct user-visible availability contract.
    // swiftlint:disable:next cyclomatic_complexity
    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        generation &+= 1
        let expected = generation
        self.request = nil
        batch = nil
        guard request.hasExactCoordinates else { return .unavailable("Select an exact episode before playing.") }
        guard request.authority == currentAuthority() else {
            return .unavailable("The source capability changed. Try again.")
        }
        let resolved = await store.perform { [bridge, idSource] manifests in
            await bridge.resolve(request, idSource: idSource, authorizedManifests: manifests)
        }
        guard generation == expected, !Task.isCancelled,
              request.authority == currentAuthority(), let batch = resolved.flatMap({ $0 }) else {
            return .unavailable("Local add-ons are unavailable until Keychain can be read.")
        }
        if batch.refreshAdmission == .limited {
            return .limited(SourcesNotice.limited)
        }
        if batch.sourcePresentationUpdateRequired {
            return .failed(SourcesNotice.updateRequired)
        }
        bridge.ownCacheWarm(batch, authority: request.authority)
        switch batch.outcome {
        case .confirmedEmpty:
            if let airs = SourcesNotice.confirmedEmpty(airWindow: request.airWindow) { return .unavailable(airs) }
            return .sources([])
        case .onlyCinemaRecordings:
            return .onlyCinemaRecordings
        case .undetermined:
            return batch.hasStreamAddons
                ? .unknown(SourcesNotice.unknown)
                : .unsupported(SourcesNotice.unsupported)
        case .sourcesUnanswered:
            return .unknown(SourcesNotice.unanswered)
        case .degraded(let scope):
            return .failed(SourcesNotice.degraded(scope))
        case .noIMDb:
            return .unsupported(MobileSourceMessages.noIMDb)
        case .streams(_, let caveat):
            guard !batch.choices.isEmpty else {
                return .unavailable("Releases were found, but none can play on this device.")
            }
            self.request = request
            self.batch = batch
            return .sources(batch.choices, caveat: caveat)
        case .refreshLimited:
            return .limited(SourcesNotice.limited)
        }
    }

    func availability(_ request: MobilePlaybackSourceRequest) async -> StreamAvailabilityState {
        guard request.authority == currentAuthority() else { return .unknown }
        let value = await store.perform { [bridge, idSource] manifests in
            await bridge.availability(request, idSource: idSource, authorizedManifests: manifests)
        }
        guard request.authority == currentAuthority() else { return .unknown }
        return value ?? .unknown
    }

    func canPrepareCachedChoices(for request: MobilePlaybackSourceRequest) -> Bool {
        request.authority == currentAuthority() && self.request == request && batch != nil
    }

    func continuationChoiceID(
        bingeGroup: String?, preferredResolution: Resolution?, for request: MobilePlaybackSourceRequest
    ) -> String? {
        guard request.authority == currentAuthority(), self.request == request, let batch else { return nil }
        return bridge.continuationChoiceID(
            in: batch, bingeGroup: bingeGroup, preferredResolution: preferredResolution
        )
    }

    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution {
        guard request.authority == currentAuthority(), self.request == request, let batch else {
            return .unavailable("That release expired. Choose it again.")
        }
        // A local plan is a one-shot capability. Retire it before yielding so cancellation or a concurrent resolve
        // can never observe and republish a batch already being consumed.
        self.request = nil
        self.batch = nil
        let plan = await store.perform { [bridge] manifests in
            bridge.plan(from: batch, choiceID: choiceID, authorizedManifests: manifests)
        }
        guard request.authority == currentAuthority(), let authorized = plan.flatMap({ $0 }) else {
            return .unavailable("That release is no longer authorized. Choose it again.")
        }
        return .plan(authorized)
    }

}
