import Foundation
import Testing
@testable import DenKit

@Suite("Library state machine")
struct LibraryStateMachineTests {
    private let id = MediaIdentifier(550, .movie)
    private func item(at: Date = Date(timeIntervalSince1970: 1000)) -> LibraryRecord {
        LibraryRecord(id: id, addedAt: at, at: at)
    }
    private let t1 = Date(timeIntervalSince1970: 1000)
    private let t2 = Date(timeIntervalSince1970: 2000)

    @Test("add to watchlist")
    func test_watchlist() {
        let result = LibraryStateMachine.addToWatchlist(item(), at: t2)
        #expect(result.status.value == .watchlist)
    }

    @Test("progress < 95% → in-progress; ≥95% → watched")
    func test_progress() {
        let inProgress = LibraryStateMachine.updateProgress(item(), to: 0.4, at: t2)
        #expect(inProgress.status.value == .inProgress)
        #expect(inProgress.progress.value == 0.4)

        let watched = LibraryStateMachine.updateProgress(item(), to: 0.96, at: t2)
        #expect(watched.status.value == .watched)
        #expect(watched.watchedAt == t2)
    }

    @Test("progress clamps to 0…1")
    func test_progressClamp() {
        #expect(LibraryStateMachine.updateProgress(item(), to: 1.5, at: t2).progress.value == 1)
        #expect(LibraryStateMachine.updateProgress(item(), to: -0.5, at: t2).progress.value == 0)
    }

    @Test("positive playback re-adds a tombstoned movie without defeating a newer removal")
    func test_playbackReactivatesTombstone() {
        var removed = item()
        removed.isDeleted = Stamped(true, at: t2)
        let t3 = Date(timeIntervalSince1970: 3000)

        let replayed = LibraryStateMachine.updateProgress(removed, to: 0.4, at: t3)
        #expect(replayed.isDeleted == Stamped(false, at: t3))
        #expect(replayed.status.value == .inProgress)

        let stale = LibraryStateMachine.updateProgress(removed, to: 0.4, at: t1)
        #expect(stale.isDeleted == removed.isDeleted)
        let zero = LibraryStateMachine.updateProgress(removed, to: 0, at: t3)
        #expect(zero.isDeleted == removed.isDeleted)

        var alreadyActive = item()
        alreadyActive.isDeleted = Stamped(false, at: t3)
        let delayed = LibraryStateMachine.updateProgress(alreadyActive, to: 0.4, at: t2)
        #expect(delayed.isDeleted == alreadyActive.isDeleted)
    }

    @Test("react records the reaction (the one taste control)")
    func test_react() {
        #expect(LibraryStateMachine.react(item(), .love, at: t2).reaction.value == .love)
        #expect(LibraryStateMachine.react(item(), .dislike, at: t2).reaction.value == .dislike)
    }

    @Test("un-watch resets the resume point in a new viewing")
    func test_unwatchStartsNewViewing() {
        var watched = LibraryStateMachine.markWatched(item(), at: t1)
        watched.timeSeconds = 7000
        let unwatched = LibraryStateMachine.unwatch(watched, at: t2)
        #expect(unwatched.progress.value == 0)
        #expect(unwatched.timeSeconds == nil)
        #expect(unwatched.viewing == 1)
    }

    @Test("replaying a finished title starts a new viewing; progress within one doesn't")
    func test_replayStartsNewViewing() {
        let watched = LibraryStateMachine.markWatched(item(), at: t1)
        let replay = LibraryStateMachine.updateProgress(watched, to: 0.1, at: t2)
        #expect(replay.viewing == 1)
        #expect(replay.status.value == .inProgress)
        #expect(LibraryStateMachine.updateProgress(replay, to: 0.2, at: t2).viewing == 1)
    }

    @Test("a removal takes a title off the watchlist without a tombstone, and leaves one not listed as it is")
    func test_removeReadd() {
        let t3 = Date(timeIntervalSince1970: 3000)
        let removed = LibraryStateMachine.remove(LibraryStateMachine.addToWatchlist(item(), at: t2), at: t3)
        #expect(removed.isActive)
        #expect(removed.status == Stamped(.none, at: t3))
        #expect(LibraryStateMachine.addToWatchlist(removed, at: t3).status.value == .watchlist)
        let watched = LibraryStateMachine.markWatched(item(), at: t2)
        #expect(LibraryStateMachine.remove(watched, at: t3) == watched)
    }
}

@Suite("Library reconciler (CC-13)")
struct LibraryReconcilerTests {
    private let id = MediaIdentifier(550, .movie)
    private let early = Date(timeIntervalSince1970: 1000)
    private let late = Date(timeIntervalSince1970: 2000)

    private func item(status: WatchStatus = .none, progress: Double = 0, deleted: Bool = false, at: Date) -> LibraryRecord {
        LibraryRecord(id: id, status: status, progress: progress, isDeleted: deleted, addedAt: early, at: at)
    }

    @Test("per-field last-write-wins")
    func test_fieldLWW() {
        let local = item(status: .watchlist, at: early)
        let remote = item(status: .inProgress, at: late)
        let merged = LibraryReconciler.merge(local, remote)
        #expect(merged.status.value == .inProgress)   // later stamp wins

        let merged2 = LibraryReconciler.merge(remote, local)   // order-independent
        #expect(merged2.status.value == .inProgress)
    }

    @Test("max-progress-wins even if the lower progress is newer")
    func test_maxProgress() {
        let far = item(progress: 0.8, at: early)     // watched further, older write
        let near = item(progress: 0.2, at: late)     // newer write, less progress
        #expect(LibraryReconciler.merge(far, near).progress.value == 0.8)
        #expect(LibraryReconciler.merge(near, far).progress.value == 0.8)
    }

    @Test("a later viewing's lower progress beats an earlier viewing's finish, in either order")
    func test_laterViewingWins() {
        var finished = item(status: .watched, progress: 1, at: early)
        finished.timeSeconds = 7000
        var reset = item(progress: 0.1, at: late)
        reset.viewing = 1
        reset.timeSeconds = 600
        for merged in [LibraryReconciler.merge(finished, reset), LibraryReconciler.merge(reset, finished)] {
            #expect(merged.progress.value == 0.1)
            #expect(merged.timeSeconds == 600)
            #expect(merged.viewing == 1)
        }
    }

    @Test("a tombstone with a later stamp is not resurrected")
    func test_tombstoneWins() {
        let edit = item(status: .watchlist, deleted: false, at: early)
        let delete = item(deleted: true, at: late)
        #expect(LibraryReconciler.merge(edit, delete).isActive == false)
    }

    @Test("an older delete does not override a newer re-add")
    func test_olderDeleteLoses() {
        let oldDelete = item(deleted: true, at: early)
        let newReadd = item(status: .watchlist, deleted: false, at: late)
        #expect(LibraryReconciler.merge(oldDelete, newReadd).isActive)
    }

    @Test("the earliest add survives, whichever side it came from")
    func test_addedAtKeepsEarliest() {
        let first = LibraryRecord(id: id, addedAt: early, at: early)
        let second = LibraryRecord(id: id, addedAt: late, at: late)
        #expect(LibraryReconciler.merge(second, first).addedAt == early)
        #expect(LibraryReconciler.merge(first, second).addedAt == early)
    }

    /// Two devices that saw the same edits in any order, merged in any grouping, must agree. The domains are
    /// tiny on purpose so exact stamp ties — where "keep the left side" used to leak in — come up constantly.
    @Test("merge is commutative, associative and idempotent over the synced state")
    func test_mergeLaws() {
        var rng = SplitMix64(seed: 0xDE_0001)
        let records = (0..<60).map { _ in randomRecord(&rng) }
        for a in records {
            #expect(LibraryReconciler.merge(a, a) == a)
            for b in records {
                #expect(LibraryReconciler.merge(a, b) == LibraryReconciler.merge(b, a))
            }
        }
        for _ in 0..<3000 {
            let (a, b, c) = (records.randomElement(using: &rng)!, records.randomElement(using: &rng)!,
                             records.randomElement(using: &rng)!)
            #expect(LibraryReconciler.merge(LibraryReconciler.merge(a, b), c)
                    == LibraryReconciler.merge(a, LibraryReconciler.merge(b, c)))
        }
    }

    private func randomRecord(_ rng: inout SplitMix64) -> LibraryRecord {
        func date() -> Date { Date(timeIntervalSince1970: [1000, 2000, 3000].randomElement(using: &rng)!) }
        var record = LibraryRecord(id: id, addedAt: date(), at: early)
        record.status = Stamped(WatchStatus.allCases.randomElement(using: &rng)!, at: date())
        record.progress = Stamped([0, 0.5, 1].randomElement(using: &rng)!, at: date())
        record.timeSeconds = [nil, 10, 20].randomElement(using: &rng)!
        record.viewing = [nil, 0, 1].randomElement(using: &rng)!
        record.reaction = Stamped(([nil] + Reaction.allCases).randomElement(using: &rng)!, at: date())
        record.isDeleted = Stamped(Bool.random(using: &rng), at: date())
        record.watchedAt = [nil, date()].randomElement(using: &rng)!
        record.schemaVersion = [1, 2].randomElement(using: &rng)!
        return record
    }
}

/// A seeded generator, so a failing law reproduces.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("In-memory library store")
struct InMemoryLibraryStoreTests {
    private let t = Date(timeIntervalSince1970: 1000)

    @Test("upsert + query watchlist / continue-watching; watched auto-clears")
    func test_queries() async {
        let store = InMemoryLibraryStore()
        let movie = MediaIdentifier(1, .movie)
        let show = MediaIdentifier(2, .tv)
        let done = MediaIdentifier(3, .movie)

        try? await store.upsert(LibraryStateMachine.addToWatchlist(LibraryRecord(id: movie, addedAt: t, at: t), at: t))
        try? await store.upsert(LibraryStateMachine.updateProgress(LibraryRecord(id: show, addedAt: t, at: t), to: 0.5, at: t))
        try? await store.upsert(LibraryStateMachine.updateProgress(LibraryRecord(id: done, addedAt: t, at: t), to: 0.99, at: t))

        #expect(await store.watchlist().map(\.id) == [movie])
        #expect(await store.continueWatching().map(\.id) == [show])   // watched (done) excluded
        #expect(await store.allActive().count == 3)
    }

    @Test("upsert reconciles concurrent edits via the reconciler")
    func test_upsertReconciles() async {
        let store = InMemoryLibraryStore()
        let id = MediaIdentifier(1, .movie)
        try? await store.upsert(LibraryRecord(id: id, progress: 0.8, addedAt: t, at: t))
        try? await store.upsert(LibraryRecord(id: id, progress: 0.2, addedAt: t, at: Date(timeIntervalSince1970: 2000)))
        #expect(await store.item(id)?.progress.value == 0.8)   // max-progress kept
    }

    @Test("un-watching a finished title through the store clears its progress")
    func test_unwatchThroughStore() async throws {
        let store = InMemoryLibraryStore()
        let id = MediaIdentifier(1, .movie)
        let watched = LibraryStateMachine.markWatched(LibraryRecord(id: id, addedAt: t, at: t), at: t)
        try await store.upsert(watched)
        try await store.upsert(LibraryStateMachine.unwatch(watched, at: Date(timeIntervalSince1970: 2000)))
        #expect(await store.item(id)?.progress.value == 0)
        #expect(await store.item(id)?.status.value == WatchStatus.none)
    }

    @Test("a concrete conditional call uses the in-memory store's atomic primitive")
    func conditionalWriteDispatchesToConcreteStore() async throws {
        let id = MediaIdentifier(1, .movie)
        var initial = LibraryRecord(id: id, status: .inProgress, progress: 0.1, timeSeconds: 60,
                                    addedAt: t, at: t)
        initial.viewing = 6
        let store = InMemoryLibraryStore([initial])
        var cadence = LibraryRecord(id: id, status: .inProgress, progress: 0.4, timeSeconds: 240,
                                    addedAt: t, at: Date(timeIntervalSince1970: 2_000))
        cadence.viewing = 6

        #expect(try await store.upsert(cadence, ifViewing: 6))
        #expect(!(try await store.upsert(initial, ifViewing: 5)))
        #expect(await store.item(id)?.progress.value == 0.4)

        let fence = LibraryRuntimeWriteFence()
        let generation = fence.setActive(true)
        let token = try #require(fence.token(for: id, requiring: generation))
        var fencedCadence = cadence
        fencedCadence.progress = .init(0.6, at: Date(timeIntervalSince1970: 3_000))
        #expect(try await store.upsert(fencedCadence, ifViewing: 6, fence: fence, token: token))
        #expect(!(try await store.upsert(initial, ifViewing: 5, fence: fence, token: token)))
        #expect(await store.item(id)?.progress.value == 0.6)
    }
}
