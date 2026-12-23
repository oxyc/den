import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Owns the raw SQLite connection so it closes deterministically in a class deinit (avoids the
/// macOS 15.4-only `isolated deinit`); the pointer is only ever touched inside the actor.
private final class SQLiteHandle: @unchecked Sendable {
    let pointer: OpaquePointer?
    init(_ pointer: OpaquePointer?) { self.pointer = pointer }
    deinit { sqlite3_close(pointer) }
}

/// On-disk SQLite-backed library store (M4-02) — **survives relaunch**, unlike
/// `InMemoryLibraryStore`. Each record is reconcile-merged (field-LWW via `LibraryReconciler`)
/// on upsert and stored as a JSON blob keyed by media id.
///
/// NOTE (AUD-11): there is no CloudKit sync — no `CKSyncEngine`, no `CKContainer`, no entitlement,
/// and `DEN_LIVE_ICLOUD` is unread. This store is local persistence only; the library reaches other
/// devices through den-edge's record log (`LibraryLog`), which merges through the same reconciler.
public actor SQLiteLibraryStore: RuntimeFencedLibraryStore {
    private let handle: SQLiteHandle
    private var db: OpaquePointer? { handle.pointer }
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// Journalled events already decoded, by id (`trackerEvents`).
    private var decodedEvents: [String: TrackerEvent] = [:]
    /// Each record as last decoded, with the bytes it was decoded from: a read of the whole library — two per
    /// library sync — decodes only the records whose stored bytes changed.
    private var decodedRecords: [String: (data: Data, record: LibraryRecord)] = [:]
    /// The `SQLiteRevision` this file keeps over its records and journalled events.
    private static let revisionName = "library"

    public enum StoreError: Error, Equatable { case open(String), schema(String) }

    /// Opens (creating if needed) the SQLite database at `path`. Use ":memory:" only in tests
    /// that don't assert persistence.
    public init(path: String) throws {
        var pointer: OpaquePointer?
        guard sqlite3_open(path, &pointer) == SQLITE_OK, pointer != nil else {
            let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(pointer)
            throw StoreError.open(message)
        }
        try Self.exec(pointer, "PRAGMA journal_mode=WAL;")
        try Self.exec(pointer, "CREATE TABLE IF NOT EXISTS records (id TEXT PRIMARY KEY, json BLOB NOT NULL);")
        try Self.exec(pointer, "CREATE TABLE IF NOT EXISTS tracker_events (id TEXT PRIMARY KEY, json BLOB NOT NULL);")
        for statement in SQLiteRevision.schema(name: Self.revisionName, tracking: ["records", "tracker_events"]) {
            try Self.exec(pointer, statement)
        }
        self.handle = SQLiteHandle(pointer)
    }

    private static func exec(_ db: OpaquePointer?, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            defer { sqlite3_free(error) }
            throw StoreError.schema(error.map { String(cString: $0) } ?? "exec failed")
        }
    }

    private static func key(_ id: MediaIdentifier) -> String {
        "\(id.mediaType.rawValue):\(id.id.rawValue)"
    }

    /// The record schema this build writes/reads. Bump whenever `LibraryRecord`'s Codable shape changes
    /// incompatibly, so a decode miss reports "stored vN vs this build vM" instead of a silent drop.
    static let currentSchemaVersion = 1

    /// Peek just the schemaVersion when the full record won't decode — always-optional so it survives
    /// any shape change.
    private struct SchemaEnvelope: Decodable { let schemaVersion: Int? }

    /// Decode a stored blob. A record that won't decode is **logged loudly, not silently dropped** — the
    /// silent drop is exactly how a watchlist disappears after a `LibraryRecord` model change. The stored
    /// schemaVersion is surfaced so the mismatch is diagnosable (and a migration can be added).
    private func decodeRecord(_ data: Data, id: String) -> LibraryRecord? {
        if let record = try? decoder.decode(LibraryRecord.self, from: data) { return record }
        let stored = (try? decoder.decode(SchemaEnvelope.self, from: data))?.schemaVersion
        DenLog.shared.error(.library,
            "library record \(id) FAILED to decode → DROPPED (stored schema \(stored.map(String.init) ?? "?"), " +
            "this build \(Self.currentSchemaVersion), \(data.count) bytes). Watchlist/progress for this title is lost.")
        return nil
    }

    private func load(_ id: MediaIdentifier) -> LibraryRecord? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT json FROM records WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, Self.key(id), -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let blob = sqlite3_column_blob(stmt, 0) else { return nil }
        let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
        return decodeRecord(data, id: Self.key(id))
    }

    private func all() -> [LibraryRecord] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id, json FROM records;", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var records: [LibraryRecord] = []
        var dropped = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "?"
            guard let blob = sqlite3_column_blob(stmt, 1) else { continue }
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 1)))
            if let decoded = decodedRecords[id], decoded.data == data {
                records.append(decoded.record)
            } else if let record = decodeRecord(data, id: id) {
                decodedRecords[id] = (data, record)
                records.append(record)
            } else {
                dropped += 1
            }
        }
        if dropped > 0 {
            DenLog.shared.error(.library, "loaded \(records.count) library records, DROPPED \(dropped) that failed to decode")
        }
        return records
    }

    public func item(_ id: MediaIdentifier) -> LibraryRecord? { load(id) }

    public func upsert(_ item: LibraryRecord) throws {
        try writeReconciled(item, against: load(item.id))
    }

    private func writeReconciled(_ item: LibraryRecord, against existing: LibraryRecord?) throws {
        do {
            try write(existing.map { LibraryReconciler.merge($0, item) } ?? item)
        } catch {
            // Callers reduce a failed write to "nothing changed" (`try?` around this call), so without a line
            // here a pull that could not persist looked exactly like a pull with nothing to persist (#33).
            DenLog.shared.error(.library, "library write failed for \(item.id): \(DenLog.errorClass(error))")
            throw error
        }
    }

    /// `async`, like the protocol requirement, so a caller holding this concrete actor reaches its atomic primitive
    /// instead of the protocol extension's fail-closed default.
    public func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int) async throws -> Bool {
        try upsertSynchronously(item, ifViewing: expectedViewing)
    }

    private func upsertSynchronously(_ item: LibraryRecord, ifViewing expectedViewing: Int) throws -> Bool {
        try Self.exec(db, "BEGIN IMMEDIATE;")
        do {
            let existing = load(item.id)
            guard (existing?.viewing ?? 0) == expectedViewing else {
                try Self.exec(db, "ROLLBACK;")
                return false
            }
            try writeReconciled(item, against: existing)
            try Self.exec(db, "COMMIT;")
            return true
        } catch {
            try? Self.exec(db, "ROLLBACK;")
            throw error
        }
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

    public func upsertAll(_ items: [LibraryRecord], fence: LibraryRuntimeWriteFence,
                          token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try fence.commit(token) { try upsertAllSynchronously(items) } != nil
    }

    public func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                       token: LibraryRuntimeWriteFence.Token) throws -> Bool {
        try fence.commit(token) { try commitSynchronously(item, events: events) } != nil
    }

    public func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try commitSynchronously(item, events: events)
    }

    private func commitSynchronously(_ item: LibraryRecord, events: [TrackerEvent]) throws {
        try Self.exec(db, "BEGIN IMMEDIATE;")
        do {
            try upsert(item)
            for event in events {
                let data = try encoder.encode(event)
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO tracker_events (id,json) VALUES (?,?);",
                                        -1, &stmt, nil) == SQLITE_OK else { throw LibraryStoreError() }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, event.id, -1, sqliteTransient)
                _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(data.count), sqliteTransient) }
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryStoreError() }
            }
            try Self.exec(db, "COMMIT;")
        } catch {
            try? Self.exec(db, "ROLLBACK;")
            throw error
        }
    }

    /// Every journalled event. A row is written once (`INSERT OR IGNORE`) and never changed or removed, so an id
    /// decoded before is the same event now: only ids new since the last read are decoded. Re-decoding the whole
    /// journal was most of the cost of a tracker reconcile, which reads it on every sync.
    public func trackerEvents() async throws -> [TrackerEvent] {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id, json FROM tracker_events ORDER BY id;", -1, &stmt, nil) == SQLITE_OK
        else { throw LibraryStoreError() }
        var events: [TrackerEvent] = []
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return events }
            guard status == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { throw LibraryStoreError() }
            let id = String(cString: text)
            if let decoded = decodedEvents[id] {
                events.append(decoded)
                continue
            }
            guard let blob = sqlite3_column_blob(stmt, 1) else { throw LibraryStoreError() }
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 1)))
            let event = try decoder.decode(TrackerEvent.self, from: data)
            decodedEvents[id] = event
            events.append(event)
        }
    }

    /// One transaction for the lot, and a row is only rewritten when the merge changed it. The backup merge
    /// runs on every foreground over the whole library, and one autocommit per record — most of them
    /// unchanged — was a WAL commit each for nothing.
    public func upsertAll(_ items: [LibraryRecord]) async throws -> Int { try upsertAllSynchronously(items) }

    private func upsertAllSynchronously(_ items: [LibraryRecord]) throws -> Int {
        try Self.exec(db, "BEGIN IMMEDIATE;")
        var changed = 0
        do {
            for item in items {
                let existing = load(item.id)
                let merged = existing.map { LibraryReconciler.merge($0, item) } ?? item
                guard merged != existing else { continue }
                try write(merged)
                changed += 1
            }
            try Self.exec(db, "COMMIT;")
        } catch {
            try? Self.exec(db, "ROLLBACK;")
            throw error
        }
        return changed
    }

    private func write(_ record: LibraryRecord) throws {
        let data = try encoder.encode(record)
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO records (id, json) VALUES (?, ?);",
                                 -1, &stmt, nil) == SQLITE_OK else { throw LibraryStoreError() }
        // A failed bind leaves the parameter NULL and `step` still succeeds, so dropping these status codes
        // writes a row whose json is missing rather than reporting that the write did not happen.
        guard sqlite3_bind_text(stmt, 1, Self.key(record.id), -1, sqliteTransient) == SQLITE_OK else {
            throw LibraryStoreError()
        }
        let boundJSON = data.withUnsafeBytes { buffer in
            sqlite3_bind_blob(stmt, 2, buffer.baseAddress, Int32(data.count), sqliteTransient)
        }
        guard boundJSON == SQLITE_OK else { throw LibraryStoreError() }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw LibraryStoreError() }
    }

    public func allActive() -> [LibraryRecord] {
        all().filter(\.isActive).sorted { $0.addedAt > $1.addedAt }
    }

    /// The file's `SQLiteRevision`: it moves in the same transaction as every write to a record or a journalled event,
    /// from any connection, and survives relaunch. nil when it cannot be read.
    public func revision() -> Int? { SQLiteRevision.read(db, name: Self.revisionName) }

    public func durableRevision() -> Int? { revision() }

    /// Unchanged since `revision`, this reads no row: the check is one small read. `async`, like every method that has a
    /// protocol extension default, so a caller holding this concrete type reaches it and not the default.
    public func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        let current = self.revision()
        if let current, current == revision { return LibraryActiveRead(revision: current, records: nil) }
        return LibraryActiveRead(revision: current, records: allActive())
    }

    public func allIncludingTombstones() -> [LibraryRecord] {
        all().sorted { $0.addedAt > $1.addedAt }
    }

    public func watchlist() -> [LibraryRecord] {
        allActive().filter { $0.status.value == .watchlist }
    }

    public func continueWatching() -> [LibraryRecord] {
        allActive().filter { $0.status.value == .inProgress }
            .sorted { $0.progress.at > $1.progress.at }
    }
}
