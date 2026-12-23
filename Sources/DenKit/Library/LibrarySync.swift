import Foundation

/// The transport seam for cross-device library sync (SYNC-03). The **merge** is already solved —
/// `LibraryReconciler` is field-LWW (CRDT-shaped) — so a backend only ships records up and pulls
/// changed ones down. The production backend is CloudKit (`CloudKitSyncBackend`, behind
/// `DEN_LIVE_ICLOUD`); tests use a fake. Always compiled — only the CloudKit *implementation* is
/// gated, so this logic is exercised without an iCloud entitlement.
public protocol RecordSyncBackend: Sendable {
    /// Ship one locally-changed record to the cloud.
    func push(_ record: LibraryRecord) async throws
    /// Records changed remotely since the last successful pull.
    func pullChanges() async throws -> [LibraryRecord]
}

/// Merges remote library changes into the local store and pushes local ones out (SYNC-03). Incoming
/// records are reconciled against the local copy via `LibraryReconciler` (field-LWW), so concurrent
/// multi-device edits converge with no bespoke conflict logic. A backend that throws (offline /
/// CloudKit unavailable) leaves the local store untouched — sync degrades to local-only, never an
/// error surfaced to the user.
public actor LibrarySyncEngine {
    private let store: any LibraryStore
    private let backend: any RecordSyncBackend

    public init(store: any LibraryStore, backend: any RecordSyncBackend) {
        self.store = store
        self.backend = backend
    }

    /// Pull remote changes and merge each into the local store. Returns how many records were merged;
    /// returns 0 (no throw) when the backend is unavailable, so callers can fire-and-forget.
    @discardableResult
    public func pullAndMerge() async -> Int {
        guard let remote = try? await backend.pullChanges() else { return 0 }
        var merged = 0
        for incoming in remote {
            let resolved: LibraryRecord
            if let local = await store.item(incoming.id) {
                resolved = LibraryReconciler.merge(local, incoming)
            } else {
                resolved = incoming
            }
            if (try? await store.upsert(resolved)) != nil { merged += 1 }
            // If the local copy carried fields the incoming record lacked, the merge differs from what
            // the cloud holds — push it back so the cloud (and other devices) converge instead of only
            // this device knowing the merged truth.
            if resolved != incoming { try? await backend.push(resolved) }
        }
        return merged
    }

    /// Push a locally-changed record; swallowed on failure (best-effort, retried next sync).
    public func push(_ record: LibraryRecord) async {
        try? await backend.push(record)
    }
}
