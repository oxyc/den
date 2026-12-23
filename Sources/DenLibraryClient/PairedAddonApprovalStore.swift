import CryptoKit
import DenKit
import Foundation
import Synchronization

/// Device-local approval for addon capabilities offered through the encrypted household settings log.
///
/// The store only reconciles a complete snapshot from a freshly authenticated, reached-head control pass. That
/// household snapshot is the install authority used by the other linked clients, so new offers install
/// automatically. An explicit local removal remains declined while it is still offered. Persisting the four sets
/// as one Keychain document prevents a crash between writes from changing either decision.
public actor PairedAddonApprovalStore {
    struct Snapshot: Sendable, Equatable {
        let approved: [URL]
        let installed: [Installed]
        let pending: [Pending]
        /// Pinned dataset keys of the approved manifests: the other half of what an approved add-on may do.
        let trusted: [String: Data]
    }

    public struct Installed: Sendable, Equatable, Identifiable {
        public let id: String
        public let host: String
    }

    public struct Pending: Sendable, Equatable, Identifiable {
        public let id: String
        public let host: String
    }

    private struct State: Codable, Equatable {
        var approved: Set<String> = []
        var pending: Set<String> = []
        var declined: Set<String> = []
        var observed: Set<String> = []
    }

    private let secure: any SecureStore
    private var state: State?
    private var trustedKeys: [String: Data] = [:]
    private nonisolated let freshness = Mutex(false)

    public init(secure: any SecureStore) {
        self.secure = secure
        switch secure.read(.mobileAddonApprovalState) {
        case .value(let json):
            state = try? JSONDecoder().decode(State.self, from: Data(json.utf8))
        case .missing:
            state = State()
        case .failed:
            state = nil
        }
    }

    nonisolated func invalidate() {
        freshness.withLock { $0 = false }
    }

    /// Reconcile the full live set. Invalid/insecure URLs never become visible, and a failed Keychain write leaves
    /// all capabilities unavailable for this pass rather than running from state that cannot survive revocation.
    func reconcile(_ offered: Set<String>, trustedKeys: [String: Data] = [:]) {
        invalidate()
        guard var next = state else { return }
        let valid = Set(offered.filter { raw in
            URL(string: raw).map(AddonClient.acceptsAddonURL) == true
        })

        let withdrawn = next.observed.subtracting(valid)
        next.approved.subtract(withdrawn)
        next.pending.subtract(withdrawn)
        next.declined.subtract(withdrawn)

        let newlyOffered = valid.subtracting(next.observed)
        // A reached-head encrypted household snapshot is already the install authority used by Den's linked
        // clients. Accept its plugins automatically, while keeping an explicit removal on this device sticky.
        next.approved.formUnion(newlyOffered.subtracting(next.declined))
        next.approved.formUnion(next.pending.subtracting(next.declined))
        next.pending.removeAll()
        next.observed = valid
        next.approved.formIntersection(valid)
        next.pending.formIntersection(valid)
        next.declined.formIntersection(valid)
        next.pending.subtract(next.approved)
        next.pending.subtract(next.declined)

        guard persist(next) else { return }
        state = next
        self.trustedKeys = trustedKeys.filter { next.observed.contains($0.key) && $0.value.count == 32 }
        freshness.withLock { $0 = true }
    }

    func snapshot() -> Snapshot? {
        guard freshness.withLock({ $0 }), let state else { return nil }
        return Snapshot(
            approved: state.approved.sorted().compactMap(URL.init(string:)),
            installed: state.approved.sorted().compactMap { raw in
                guard let url = URL(string: raw) else { return nil }
                return Installed(id: approvalID(raw), host: url.host ?? "Private addon")
            },
            pending: state.pending.sorted().compactMap { raw in
                guard let url = URL(string: raw) else { return nil }
                return Pending(id: approvalID(raw), host: url.host ?? "Private addon")
            },
            trusted: trustedKeys.filter { state.approved.contains($0.key) }
        )
    }

    /// Lends approved install URLs to an internal capability resolver for one operation, then requires the exact
    /// fresh set to still be current. The URLs are never published as application state or returned to a view.
    public func perform<T: Sendable>(
        _ operation: @Sendable ([URL]) async -> T
    ) async -> T? {
        guard freshness.withLock({ $0 }), let state else { return nil }
        let held = state.approved
        let urls = held.sorted().compactMap(URL.init(string:))
        let result = await operation(urls)
        guard !Task.isCancelled, freshness.withLock({ $0 }), self.state?.approved == held else { return nil }
        return result
    }

    /// Lends only approved manifest URLs whose exact encrypted `trust` entry pinned a valid Ed25519 key in the
    /// same reached-head snapshot. This stronger capability is required for Kid-policy metadata evidence.
    public func performTrustedDatasets<T: Sendable>(
        _ operation: @Sendable ([(manifest: URL, publicKey: Data)]) async -> T
    ) async -> T? {
        guard freshness.withLock({ $0 }), let state else { return nil }
        let held = state.approved
        let heldTrust = trustedKeys
        let providers = held.sorted().compactMap { raw -> (URL, Data)? in
            guard let url = URL(string: raw), let key = heldTrust[raw], key.count == 32 else { return nil }
            return (url, key)
        }
        let result = await operation(providers)
        guard !Task.isCancelled, freshness.withLock({ $0 }), self.state?.approved == held,
              trustedKeys == heldTrust else { return nil }
        return result
    }

    func approve(_ id: String) -> Bool {
        guard freshness.withLock({ $0 }), var next = state,
              let raw = next.pending.first(where: { approvalID($0) == id }) else { return false }
        next.pending.remove(raw)
        next.declined.remove(raw)
        next.approved.insert(raw)
        guard persist(next) else { return false }
        state = next
        return true
    }

    func decline(_ id: String) -> Bool {
        guard freshness.withLock({ $0 }), var next = state,
              let raw = next.pending.first(where: { approvalID($0) == id }) else { return false }
        next.pending.remove(raw)
        next.approved.remove(raw)
        next.declined.insert(raw)
        guard persist(next) else { return false }
        state = next
        return true
    }

    func revoke(_ id: String) -> Bool {
        guard freshness.withLock({ $0 }), var next = state,
              let raw = next.approved.first(where: { approvalID($0) == id }) else { return false }
        next.approved.remove(raw)
        // Treat a local revocation like an explicit decline while the household continues offering it.
        next.declined.insert(raw)
        guard persist(next) else { return false }
        state = next
        return true
    }

    private func persist(_ value: State) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        return secure.set(String(decoding: data, as: UTF8.self), for: .mobileAddonApprovalState)
    }

    /// Opaque stable UI identity. It intentionally cannot be reversed into a credential-bearing install URL.
    private func approvalID(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
