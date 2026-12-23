import Foundation
import Testing
@testable import DenKit

/// SYNC-03 — the sync engine merges remote library changes through the existing field-LWW
/// `LibraryReconciler` and degrades to local-only when the backend is unavailable.
@Suite("LibrarySyncEngine (SYNC-03)")
struct LibrarySyncEngineTests {
    /// A fake cloud backend: serves a fixed change set (or throws to simulate "unavailable").
    private struct FakeBackend: RecordSyncBackend {
        let changes: [LibraryRecord]
        let fails: Bool
        final class Pushed: @unchecked Sendable { var records: [LibraryRecord] = [] }
        let pushed = Pushed()
        init(changes: [LibraryRecord] = [], fails: Bool = false) { self.changes = changes; self.fails = fails }
        func push(_ record: LibraryRecord) async throws {
            if fails { throw LibraryStoreError() }
            pushed.records.append(record)
        }
        func pullChanges() async throws -> [LibraryRecord] {
            if fails { throw LibraryStoreError() }
            return changes
        }
    }

    private let t0 = Date(timeIntervalSince1970: 1_000)

    @Test("a remote record with no local copy is inserted")
    func test_sync_insertsRemote() async {
        let remote = LibraryRecord(id: MediaIdentifier(1, .movie), status: .watchlist, addedAt: t0, at: t0)
        let store = InMemoryLibraryStore()
        let engine = LibrarySyncEngine(store: store, backend: FakeBackend(changes: [remote]))

        let merged = await engine.pullAndMerge()

        #expect(merged == 1)
        #expect(await store.item(MediaIdentifier(1, .movie))?.status.value == .watchlist)
    }

    @Test("a newer remote field wins over the local copy via the reconciler")
    func test_sync_mergesByFieldLWW() async {
        let id = MediaIdentifier(1, .movie)
        // Local: watchlist at t0. Remote: watched at t0+100 (newer) → merge should land on watched.
        let local = LibraryRecord(id: id, status: .watchlist, addedAt: t0, at: t0)
        let store = InMemoryLibraryStore([local])
        let newer = t0.addingTimeInterval(100)
        let remote = LibraryStateMachine.markWatched(local, at: newer)
        let engine = LibrarySyncEngine(store: store, backend: FakeBackend(changes: [remote]))

        await engine.pullAndMerge()

        #expect(await store.item(id)?.status.value == .watched)
    }

    @Test("a merge that adds a local field is pushed back so the cloud converges")
    func test_sync_pushesMergedBack() async {
        let id = MediaIdentifier(1, .movie)
        let base = LibraryRecord(id: id, status: .watchlist, addedAt: t0, at: t0)   // reaction nil @ t0
        let local = LibraryStateMachine.react(base, .love, at: t0.addingTimeInterval(50))   // local has a newer reaction
        let incoming = LibraryStateMachine.markWatched(base, at: t0.addingTimeInterval(100)) // remote: watched, no reaction
        let backend = FakeBackend(changes: [incoming])
        let engine = LibrarySyncEngine(store: InMemoryLibraryStore([local]), backend: backend)

        await engine.pullAndMerge()

        // The merged record (watched + .love) is pushed back — the cloud only knew watched + no reaction.
        #expect(backend.pushed.records.contains { $0.id == id && $0.reaction.value == .love && $0.status.value == .watched })
    }

    @Test("an unavailable backend merges nothing, no throw")
    func test_sync_unavailableIsLocalOnly() async {
        let store = InMemoryLibraryStore([LibraryRecord(id: MediaIdentifier(1, .movie), status: .watchlist, addedAt: t0, at: t0)])
        let engine = LibrarySyncEngine(store: store, backend: FakeBackend(fails: true))

        let merged = await engine.pullAndMerge()

        #expect(merged == 0)
        #expect(await store.item(MediaIdentifier(1, .movie)) != nil)   // local untouched
    }
}
