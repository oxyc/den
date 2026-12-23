import Dispatch

/// A library store opened off the caller's thread: `open` runs on a background queue from init, and every call waits
/// for it, so nothing reads the library as empty merely because it has not opened yet. Whatever `open` returns — the
/// SQLite store, or the fallback it chose and reported when that failed — answers every call.
public final class OpeningLibraryStore: RuntimeFencedLibraryStore {
    private let opening: Task<any LibraryStore, Never>

    public init(_ open: @escaping @Sendable () -> any LibraryStore) {
        // Run the synchronous open on GCD rather than Swift's cooperative pool so blocking SQLite I/O
        // (or a held test gate) cannot starve cooperative threads on low-core hosts.
        opening = Task {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: open())
                }
            }
        }
    }

    /// The store, once open.
    public var opened: any LibraryStore {
        get async { await opening.value }
    }

    public func item(_ id: MediaIdentifier) async -> LibraryRecord? { await opened.item(id) }
    public func upsert(_ item: LibraryRecord) async throws { try await opened.upsert(item) }
    public func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int) async throws -> Bool {
        try await opened.upsert(item, ifViewing: expectedViewing)
    }
    public func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                       token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        guard let store = await opened as? any RuntimeFencedLibraryStore else { return false }
        return try await store.upsert(item, fence: fence, token: token)
    }
    public func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int,
                       fence: LibraryRuntimeWriteFence, token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        guard let store = await opened as? any RuntimeFencedLibraryStore else { return false }
        return try await store.upsert(
            item, ifViewing: expectedViewing, fence: fence, token: token
        )
    }
    public func upsertAll(_ items: [LibraryRecord], fence: LibraryRuntimeWriteFence,
                          token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        guard let store = await opened as? any RuntimeFencedLibraryStore else { return false }
        return try await store.upsertAll(items, fence: fence, token: token)
    }
    public func allActive() async -> [LibraryRecord] { await opened.allActive() }
    public func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        await opened.activeRecords(unlessAt: revision)
    }
    public func revision() async -> Int? { await opened.revision() }
    public func durableRevision() async -> Int? { await opened.durableRevision() }
    public func allIncludingTombstones() async -> [LibraryRecord] { await opened.allIncludingTombstones() }
    public func watchlist() async -> [LibraryRecord] { await opened.watchlist() }
    public func continueWatching() async -> [LibraryRecord] { await opened.continueWatching() }
    public func upsertAll(_ items: [LibraryRecord]) async throws -> Int { try await opened.upsertAll(items) }
    public func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try await opened.commit(item, events: events)
    }
    public func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                       token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        guard let store = await opened as? any RuntimeFencedLibraryStore else { return false }
        return try await store.commit(item, events: events, fence: fence, token: token)
    }
    public func trackerEvents() async throws -> [TrackerEvent] { try await opened.trackerEvents() }
}
