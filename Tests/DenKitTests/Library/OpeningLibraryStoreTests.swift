@testable import DenKit
import Foundation
import Testing

/// The library store the app opens at launch: opened off the caller's thread, and a read asked for before it has
/// opened waits for it rather than answering from nothing.
@Suite("Opening library store")
struct OpeningLibraryStoreTests {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        var read: Bool? { lock.withLock { value } }
        func set(_ new: Bool) { lock.withLock { value = new } }
    }

    private static let record = LibraryRecord(id: MediaIdentifier(550, .movie), status: .watchlist, progress: 0,
                                              timeSeconds: nil, isDeleted: false,
                                              addedAt: Date(timeIntervalSince1970: 1_700_000_000), watchedAt: nil,
                                              title: "Fight Club", posterPath: "/f.jpg", voteAverage: 8,
                                              at: Date(timeIntervalSince1970: 1_700_000_000))

    private enum FenceMutation {
        case none
        case deactivate
        case invalidateGeneration
    }

    private func tempLibrary() throws -> (directory: URL, path: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("opening-library-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("library.sqlite").path)
    }

    private func viewing(_ number: Int, progress: Double, seconds: Double, at: TimeInterval) -> LibraryRecord {
        let stamp = Date(timeIntervalSince1970: at)
        var record = LibraryRecord(
            id: Self.record.id, status: .inProgress, progress: progress, timeSeconds: seconds, playing: false,
            addedAt: Self.record.addedAt, title: Self.record.title, at: stamp
        )
        record.viewing = number
        return record
    }

    @MainActor
    @Test("a read asked for before the store has opened waits for it, and the open runs off the main thread")
    func earlyReadWaits() async {
        let release = DispatchSemaphore(value: 0)
        let openedOnMain = Flag()
        let store = OpeningLibraryStore {
            openedOnMain.set(Thread.isMainThread)
            release.wait()   // still opening when the reads below are asked for
            return InMemoryLibraryStore([Self.record])
        }
        let early = Task { await store.allActive() }
        let item = Task { await store.item(Self.record.id) }
        release.signal()
        #expect(await early.value == [Self.record], "not the empty library of a store not yet open")
        #expect(await item.value == Self.record)
        #expect(openedOnMain.read == false)
    }

    @Test("writes reach the opened store")
    func writesForward() async throws {
        let backing = InMemoryLibraryStore()
        let store = OpeningLibraryStore { backing }
        try await store.upsert(Self.record)
        #expect(await backing.item(Self.record.id) == Self.record)
        #expect(await store.watchlist() == [Self.record])
    }

    @Test("conditional success and rejection reach the opened SQLite store")
    func conditionalWritesForward() async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let backing = try SQLiteLibraryStore(path: fixture.path)
        let initial = viewing(6, progress: 0.1, seconds: 240, at: 6)
        try await backing.upsert(initial)
        let store = OpeningLibraryStore { backing }
        let cadence = viewing(6, progress: 0.4, seconds: 960, at: 7)

        #expect(try await store.upsert(cadence, ifViewing: 6))
        let accepted = try #require(await backing.item(Self.record.id))
        #expect(accepted.progress.value == 0.4)
        #expect(!(try await store.upsert(viewing(5, progress: 1, seconds: 2_400, at: 8), ifViewing: 5)))
        #expect(await backing.item(Self.record.id) == accepted)
    }

    @Test("fenced conditional success and stale-viewing rejection reach the opened SQLite store")
    func fencedConditionalWritesForward() async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let backing = try SQLiteLibraryStore(path: fixture.path)
        let initial = viewing(6, progress: 0.1, seconds: 240, at: 6)
        try await backing.upsert(initial)
        let store = OpeningLibraryStore { backing }
        let fence = LibraryRuntimeWriteFence()
        let generation = fence.setActive(true)
        let token = try #require(fence.token(for: initial.id, requiring: generation))

        #expect(try await store.upsert(
            viewing(6, progress: 0.4, seconds: 960, at: 7),
            ifViewing: 6, fence: fence, token: token
        ))
        let accepted = try #require(await backing.item(initial.id))
        #expect(accepted.progress.value == 0.4)
        #expect(!(try await store.upsert(
            viewing(5, progress: 1, seconds: 2_400, at: 8),
            ifViewing: 5, fence: fence, token: token
        )))
        #expect(await backing.item(initial.id) == accepted)
    }

    @Test("a store without an atomic conditional primitive fails closed through the opening adapter")
    func conditionalWriteFailsClosedForNonAtomicStore() async throws {
        let initial = viewing(6, progress: 0.1, seconds: 240, at: 6)
        let backing = NonAtomicLibraryStore(seed: initial)
        let store = OpeningLibraryStore { backing }
        let candidate = viewing(6, progress: 0.4, seconds: 960, at: 7)

        #expect(!(try await store.upsert(candidate, ifViewing: 6)))
        let fence = LibraryRuntimeWriteFence()
        let generation = fence.setActive(true)
        let token = try #require(fence.token(for: initial.id, requiring: generation))
        #expect(!(try await store.upsert(
            candidate, ifViewing: 6, fence: fence, token: token
        )))
        #expect(await backing.item(initial.id) == initial)
    }

    @Test("runtime deactivation or generation invalidation overtakes a conditional request waiting for open")
    func runtimeRevocationRejectsWaitingConditionalWrite() async throws {
        try await assertFencedWrite(.none)
        try await assertRevokedWrite(.deactivate)
        try await assertRevokedWrite(.invalidateGeneration)
    }

    private func assertRevokedWrite(_ mutation: FenceMutation) async throws {
        try await assertFencedWrite(mutation)
    }

    private func assertFencedWrite(_ mutation: FenceMutation) async throws {
        let fixture = try tempLibrary()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let backing = try SQLiteLibraryStore(path: fixture.path)
        let initial = viewing(6, progress: 0.1, seconds: 240, at: 6)
        try await backing.upsert(initial)
        let before = try #require(await backing.revision())
        let openingStarted = AsyncStream.makeStream(of: Void.self)
        let releaseOpen = DispatchSemaphore(value: 0)
        let store = OpeningLibraryStore {
            openingStarted.continuation.yield(())
            releaseOpen.wait()
            return backing
        }
        var openingIterator = openingStarted.stream.makeAsyncIterator()
        _ = await openingIterator.next()

        let fence = LibraryRuntimeWriteFence()
        let generation = fence.setActive(true)
        let token = try #require(fence.token(for: initial.id, requiring: generation))
        let requestStarted = AsyncStream.makeStream(of: Void.self)
        let request = Task {
            requestStarted.continuation.yield(())
            return try await store.upsert(
                viewing(6, progress: 0.4, seconds: 960, at: 7),
                ifViewing: 6, fence: fence, token: token
            )
        }
        var requestIterator = requestStarted.stream.makeAsyncIterator()
        _ = await requestIterator.next()
        let expectsSuccess: Bool
        switch mutation {
        case .none:
            expectsSuccess = true
        case .deactivate:
            expectsSuccess = false
            fence.setActive(false)
        case .invalidateGeneration:
            expectsSuccess = false
            fence.invalidate()
        }
        releaseOpen.signal()

        let accepted = try await request.value
        if expectsSuccess {
            #expect(accepted)
            #expect(await backing.item(initial.id)?.progress.value == 0.4)
            #expect(await backing.revision() == before + 1)
        } else {
            #expect(!accepted)
            #expect(await backing.item(initial.id) == initial)
            #expect(await backing.revision() == before)
        }
    }
}

/// Deliberately has only the ordinary `LibraryStore` write. Its conditional witness is the protocol's fail-closed
/// default, which lets the adapter test prove it never synthesizes a read-then-write CAS.
private struct NonAtomicLibraryStore: LibraryStore {
    let backing: InMemoryLibraryStore

    init(seed: LibraryRecord) { backing = InMemoryLibraryStore([seed]) }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await backing.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
    func allActive() async -> [LibraryRecord] { await backing.allActive() }
    func revision() async -> Int? { await backing.revision() }
    func durableRevision() async -> Int? { await backing.durableRevision() }
    func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
}
