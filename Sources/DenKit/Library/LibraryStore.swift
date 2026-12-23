import Foundation

/// Pure transitions for a library record (M4-01 state machine):
/// unseen → watchlist → in-progress → watched (≥95%). Each takes a timestamp so
/// the result carries fresh field-LWW stamps.
public enum LibraryStateMachine {
    public static func addToWatchlist(_ item: LibraryRecord, at: Date) -> LibraryRecord {
        var result = item
        result.isDeleted = Stamped(false, at: at)   // un-tombstone on re-add
        if item.status.value == .none || item.status.value == .watched {
            result.status = Stamped(.watchlist, at: at)
        }
        return result
    }

    public static func updateProgress(_ item: LibraryRecord, to progress: Double, at: Date) -> LibraryRecord {
        var result = item
        let clamped = min(1, max(0, progress))
        // Playing a title whose viewing already reached the end is a replay: start a new viewing, or the
        // finished one's 100% outvotes every new position and resume lands at the credits.
        if item.progress.value >= LibraryRecord.watchedThreshold, clamped < LibraryRecord.watchedThreshold {
            result.viewing = (item.viewing ?? 0) + 1
        }
        // Positive playback is an explicit re-add. Advance the active stamp even when this copy had not observed a
        // concurrent tombstone yet, so a later merge orders that removal against the playback that actually happened.
        // A same/newer tombstone still wins, and a zero-position receipt does not resurrect the title.
        if clamped > 0, at > item.isDeleted.at {
            result.isDeleted = Stamped(false, at: at)
        }
        result.progress = Stamped(clamped, at: at)
        if clamped >= LibraryRecord.watchedThreshold {
            result.status = Stamped(.watched, at: at)
            result.watchedAt = item.watchedAt ?? at
        } else if clamped > 0 {
            result.status = Stamped(.inProgress, at: at)
        }
        return result
    }

    public static func markWatched(_ item: LibraryRecord, at: Date) -> LibraryRecord {
        var result = item
        result.isDeleted = Stamped(false, at: at)
        result.status = Stamped(.watched, at: at)
        result.progress = Stamped(1, at: at)
        result.playing = nil
        result.watchedAt = item.watchedAt ?? at
        return result
    }

    public static func react(_ item: LibraryRecord, _ reaction: Reaction?, at: Date) -> LibraryRecord {
        var result = item
        result.reaction = Stamped(reaction, at: at)
        return result
    }

    /// Clear the watched status (the "Seen" toggle off). Leaves the reaction untouched — "Seen"
    /// and the love/like/dislike opinion are independent axes. Starts a new viewing so the reset resume
    /// point survives the reconciler's max-progress rule.
    public static func unwatch(_ item: LibraryRecord, at: Date) -> LibraryRecord {
        var result = item
        result.status = Stamped(.none, at: at)
        result.progress = Stamped(0, at: at)
        result.timeSeconds = nil
        result.playing = nil
        result.viewing = (item.viewing ?? 0) + 1
        result.watchedAt = nil
        return result
    }

    /// Off the watchlist, and nothing else: what was watched stays watched until the viewer marks it unseen, so the
    /// title is never tombstoned. A listed title goes to `none`; the push sends that as den-core's `watchlist_remove`
    /// (`LibraryLog.filmWrites`), which puts a film it still shows a play of back to `watched`. A title that is not
    /// listed is left as it is.
    public static func remove(_ item: LibraryRecord, at: Date) -> LibraryRecord {
        guard item.isActive, item.status.value == .watchlist else { return item }
        var result = item
        result.status = Stamped(.none, at: at)
        return result
    }
}

/// The library persistence seam (M4-01). The production store is **SQLiteData**
/// (local SQLite; cross-device CloudKit sync is **not built** — deferred post-v1, AUD-11);
/// `InMemoryLibraryStore` is the headless-tested double + the local-only fallback.
/// Writes go through `LibraryReconciler` so concurrent edits converge.
/// A library persistence failure (e.g. the SQLite write failed) — surfaced so the app can tell
/// the user instead of silently dropping the action (UX-06).
public struct LibraryStoreError: Error, Equatable { public init() {} }

/// One read of the active records (`LibraryStore.activeRecords(unlessAt:)`).
public struct LibraryActiveRead: Sendable {
    /// Moves whenever the store's records may have changed; nil when the store cannot tell.
    public let revision: Int?
    /// `allActive()`, or nil when the store is still at the revision asked about.
    public let records: [LibraryRecord]?

    public init(revision: Int?, records: [LibraryRecord]?) {
        self.revision = revision
        self.records = records
    }
}

public protocol LibraryStore: Sendable {
    func item(_ id: MediaIdentifier) async -> LibraryRecord?
    /// Insert or reconcile-merge a record. Throws if the write fails.
    func upsert(_ item: LibraryRecord) async throws
    /// Atomically reconcile a record only while the stored playback viewing is still the expected one.
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int) async throws -> Bool
    /// All active (non-tombstoned) records.
    func allActive() async -> [LibraryRecord]
    /// `allActive()` with the store's revision, read together; no records when nothing was written since
    /// `revision`. A store that keeps no revision always lists them.
    func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead
    /// Moves whenever a record or a journalled event may have changed; nil when the store cannot tell. Read before
    /// the records, so a write racing the read moves it past the value the reader keeps. No default: one in a
    /// protocol extension is what a call on the concrete actor resolves to (its own method is synchronous, and an
    /// async caller prefers the async overload), and that default said nil.
    func revision() async -> Int?
    /// `revision()` as it holds across launches: equal values in any two processes mean the same stored records and
    /// events, so a later launch may trust work it did against that value. nil when the store cannot promise that —
    /// an in-memory store, whose counter starts again with it.
    func durableRevision() async -> Int?
    /// **Every** record including tombstones — for a reconcile-correct backup (deletes must propagate).
    func allIncludingTombstones() async -> [LibraryRecord]
    func watchlist() async -> [LibraryRecord]
    func continueWatching() async -> [LibraryRecord]
    /// Reconcile-merge many records at once, returning how many actually changed. A store that can batch
    /// (SQLite: one transaction, unchanged rows never rewritten) should; the default merges one by one.
    func upsertAll(_ items: [LibraryRecord]) async throws -> Int
    /// User actions only: state and intent must commit together. Import paths use ordinary upsert.
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws
    func trackerEvents() async throws -> [TrackerEvent]
}

/// A synchronous commit gate shared by a profile runtime and its durable store. Holding this lock around the
/// actual mutation makes write revocation a linearization point rather than a best-effort cancellation.
public final class LibraryRuntimeWriteFence: @unchecked Sendable {
    public struct Token: Sendable {
        fileprivate let authority: LibraryRuntimeWriteFence
        fileprivate let generation: UInt64
        fileprivate let title: MediaIdentifier?
        fileprivate let titleGeneration: UInt64
    }

    private let lock = NSLock()
    private var active = true
    private var writable = true
    private var generation: UInt64 = 0
    private var titleGenerations: [MediaIdentifier: UInt64] = [:]

    public init() {}

    @discardableResult public func setActive(_ value: Bool) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard active != value else { return generation }
        active = value
        generation &+= 1
        return generation
    }

    @discardableResult public func setWritable(_ value: Bool) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard writable != value else { return generation }
        writable = value
        generation &+= 1
        return generation
    }

    /// Revoke work captured under an earlier content authority without changing runtime activity/writability.
    @discardableResult public func invalidate() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        return generation
    }

    public func invalidate(_ titles: Set<MediaIdentifier>) {
        guard !titles.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for title in titles { titleGenerations[title, default: 0] &+= 1 }
    }

    public func token(for title: MediaIdentifier? = nil, requiring expected: UInt64) -> Token? {
        lock.lock()
        defer { lock.unlock() }
        guard active, writable, generation == expected else { return nil }
        return Token(
            authority: self, generation: generation, title: title,
            titleGeneration: title.map { titleGenerations[$0, default: 0] } ?? 0
        )
    }

    public func commit<T>(_ expected: UInt64, _ operation: () throws -> T) rethrows -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard active, writable, generation == expected else { return nil }
        return try operation()
    }

    public func commit<T>(_ token: Token, _ operation: () throws -> T) rethrows -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard token.authority === self, active, writable, generation == token.generation else { return nil }
        if let title = token.title,
           titleGenerations[title, default: 0] != token.titleGeneration { return nil }
        return try operation()
    }
}

public protocol RuntimeFencedLibraryStore: LibraryStore {
    func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int,
                fence: LibraryRuntimeWriteFence, token: LibraryRuntimeWriteFence.Token) async throws -> Bool
    /// `upsertAll` behind the fence: false when the fence refused the write. A store that can batch writes the lot in
    /// one transaction; the default writes them one by one and stops at the first refusal.
    func upsertAll(_ items: [LibraryRecord], fence: LibraryRuntimeWriteFence,
                   token: LibraryRuntimeWriteFence.Token) async throws -> Bool
    func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool
}

public extension RuntimeFencedLibraryStore {
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int,
                fence: LibraryRuntimeWriteFence, token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        _ = item
        _ = expectedViewing
        _ = fence
        _ = token
        return false
    }

    func upsertAll(_ items: [LibraryRecord], fence: LibraryRuntimeWriteFence,
                   token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        for item in items {
            guard try await upsert(item, fence: fence, token: token) else { return false }
        }
        return true
    }
}

public extension LibraryStore {
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int) async throws -> Bool {
        _ = item
        _ = expectedViewing
        // A read followed by ordinary upsert is not an implementation: another process can replace the viewing
        // between them. Stores without an atomic primitive fail closed.
        return false
    }
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        // A store without a journal must fail closed, not silently drop tracker intent.
        guard events.isEmpty else { throw LibraryStoreError() }
        try await upsert(item)
    }
    func trackerEvents() async throws -> [TrackerEvent] { [] }
    func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        LibraryActiveRead(revision: nil, records: await allActive())
    }
    func upsertAll(_ items: [LibraryRecord]) async throws -> Int {
        var changed = 0
        for item in items {
            let before = await self.item(item.id)
            try await upsert(item)
            if await self.item(item.id) != before { changed += 1 }
        }
        return changed
    }
}

/// Headless-testable in-memory store + local-only fallback.
public actor InMemoryLibraryStore: RuntimeFencedLibraryStore {
    private var storage: [MediaIdentifier: LibraryRecord] = [:]
    private var events: [String: TrackerEvent] = [:]
    /// Counts writes, for `activeRecords(unlessAt:)`.
    private var writes = 0

    public func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try commitSynchronously(item, events: events)
    }
    public func trackerEvents() async throws -> [TrackerEvent] { Array(events.values) }

    public init(_ seed: [LibraryRecord] = []) {
        storage = Dictionary(uniqueKeysWithValues: seed.map { ($0.id, $0) })
    }

    public func item(_ id: MediaIdentifier) -> LibraryRecord? { storage[id] }

    public func upsert(_ item: LibraryRecord) throws {
        writes += 1
        if let existing = storage[item.id] {
            storage[item.id] = LibraryReconciler.merge(existing, item)
        } else {
            storage[item.id] = item
        }
    }

    /// `async`, like the protocol requirement, so a caller holding this concrete actor reaches its atomic primitive
    /// instead of the protocol extension's fail-closed default.
    public func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int) async throws -> Bool {
        try upsertSynchronously(item, ifViewing: expectedViewing)
    }

    private func upsertSynchronously(_ item: LibraryRecord, ifViewing expectedViewing: Int) throws -> Bool {
        guard (storage[item.id]?.viewing ?? 0) == expectedViewing else { return false }
        try upsert(item)
        return true
    }

    public func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                       token: LibraryRuntimeWriteFence.Token) throws -> Bool {
        try fence.commit(token) { try upsert(item) } != nil
    }

    public func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int,
                       fence: LibraryRuntimeWriteFence,
                       token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try fence.commit(token) { try upsertSynchronously(item, ifViewing: expectedViewing) } ?? false
    }

    public func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                       token: LibraryRuntimeWriteFence.Token) throws -> Bool {
        try fence.commit(token) { try commitSynchronously(item, events: events) } != nil
    }

    private func commitSynchronously(_ item: LibraryRecord, events: [TrackerEvent]) throws {
        try upsert(item)
        for event in events { self.events[event.id] = event }
    }

    public func allActive() -> [LibraryRecord] {
        storage.values.filter(\.isActive).sorted { $0.addedAt > $1.addedAt }
    }

    /// `async`, as `SQLiteLibraryStore`'s is, so a caller holding this type reaches it and not the extension default.
    public func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        LibraryActiveRead(revision: writes, records: revision == writes ? nil : allActive())
    }

    public func revision() -> Int? { writes }

    /// Its counter starts again with every store, so it promises nothing across launches.
    public func durableRevision() -> Int? { nil }

    public func allIncludingTombstones() -> [LibraryRecord] {
        storage.values.sorted { $0.addedAt > $1.addedAt }
    }

    public func watchlist() -> [LibraryRecord] {
        allActive().filter { $0.status.value == .watchlist }
    }

    /// In-progress only — watched (≥95%) auto-clears from Continue Watching (SPEC).
    public func continueWatching() -> [LibraryRecord] {
        allActive().filter { $0.status.value == .inProgress }
            .sorted { $0.progress.at > $1.progress.at }
    }
}
