import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A single SQLite table of key → blob, for state that changes one entry at a time and often.
///
/// A UserDefaults blob has to be re-encoded and rewritten whole for every change; the player records its
/// position every few seconds, so a few hundred episode marks meant the entire set went to disk each tick.
/// Here a change is one row. Access to the shared SQLite connection is serialized so selected writes can be
/// queued off the caller's actor without racing reads or other mutations.
public final class KeyValueTable: @unchecked Sendable {
    public struct ConditionalReplacement: Sendable {
        public let key: String
        public let expected: Data?
        public let replacement: Data?

        public init(key: String, expected: Data?, replacement: Data?) {
            self.key = key
            self.expected = expected
            self.replacement = replacement
        }
    }

    private let db: OpaquePointer?
    private let table: String
    /// SQLite's connection is shared by the main-actor ledger and its background state writer. The lock keeps
    /// those accesses serialized; the queue keeps frequent page-state writes off the main thread and ordered.
    /// Recursive so a `transaction` body can call `apply` (and nested `transaction`s) on the thread that holds it.
    private let access = NSRecursiveLock()
    /// Open `transaction` scopes on the thread holding `access`. Only that thread reads or writes it.
    private var depth = 0
    private let writer = DispatchQueue(label: "fi.oxy.den.key-value-writer", qos: .utility)
    private let writerMarker = DispatchSpecificKey<Bool>()

    public enum TableError: Error, Equatable { case open(String), statement(String) }

    /// Opens (creating if needed) `table` in the SQLite file at `path`. ":memory:" for tests. `tracksRevision` keeps a
    /// `SQLiteRevision` over the table, for `revision()`.
    public init(path: String, table: String, tracksRevision: Bool = false) throws {
        precondition(table.first?.isLetter == true && table.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") },
                     "table name is interpolated into SQL")
        var pointer: OpaquePointer?
        guard sqlite3_open(path, &pointer) == SQLITE_OK, pointer != nil else {
            let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(pointer)
            throw TableError.open(message)
        }
        db = pointer
        self.table = table
        writer.setSpecific(key: writerMarker, value: true)
        try exec("PRAGMA journal_mode=WAL;")
        // A deleted row is overwritten rather than left in a free page: a row replaced by a sealed copy is gone.
        try exec("PRAGMA secure_delete=ON;")
        try exec("CREATE TABLE IF NOT EXISTS \(table) (key TEXT PRIMARY KEY, value BLOB NOT NULL);")
        if tracksRevision {
            for statement in SQLiteRevision.schema(name: table, tracking: [table]) { try exec(statement) }
        }
    }

    deinit { sqlite3_close(db) }

    /// The table's `SQLiteRevision`, as committed: it moves with every row written or removed, from any connection,
    /// and survives relaunch. nil for a table opened without `tracksRevision`.
    public func revision() -> Int? {
        finishBackgroundWrites()
        access.lock()
        defer { access.unlock() }
        return SQLiteRevision.read(db, name: table)
    }

    /// Every row.
    public func all() -> [String: Data] {
        (try? readAll()) ?? [:]
    }

    /// For durable queues/journals: a failed read must not masquerade as an empty store.
    public func readAll() throws -> [String: Data] {
        finishBackgroundWrites()
        access.lock()
        defer { access.unlock() }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT key, value FROM \(table);", -1, &stmt, nil) == SQLITE_OK else {
            throw TableError.statement("read failed")
        }
        var rows: [String: Data] = [:]
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return rows }
            guard status == SQLITE_ROW else { throw TableError.statement("read interrupted") }
            guard let key = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
            let bytes = sqlite3_column_blob(stmt, 1)
            rows[key] = bytes.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, 1))) } ?? Data()
        }
    }

    /// One exact row. Unlike `all()`, storage failure is preserved for callers whose durable acknowledgement
    /// depends on distinguishing an absent key from an unreadable database.
    public func read(_ key: String) throws -> Data? {
        finishBackgroundWrites()
        access.lock()
        defer { access.unlock() }
        return try readLocked(key)
    }

    /// Replace only rows that still equal the caller's after-image, in one write transaction. Each key is point-read;
    /// a newer writer owns a row whose bytes differ, so that row is left alone. This is for bounded rollback receipts,
    /// not bulk reconciliation, and deliberately never reads the whole table.
    public func replaceMatching(_ replacements: [ConditionalReplacement]) throws {
        guard !replacements.isEmpty else { return }
        finishBackgroundWrites()
        try transaction {
            var put: [(key: String, value: Data)] = []
            var delete: [String] = []
            for replacement in replacements where try readLocked(replacement.key) == replacement.expected {
                if let value = replacement.replacement {
                    put.append((replacement.key, value))
                } else {
                    delete.append(replacement.key)
                }
            }
            try apply(put: put, delete: delete)
        }
    }

    /// `access` is already held by the caller. Keeping the SQL here lets conditional replacement point-read inside
    /// its BEGIN IMMEDIATE transaction without re-running the background-writer barrier and risking lock inversion.
    private func readLocked(_ key: String) throws -> Data? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT value FROM \(table) WHERE key = ? LIMIT 1;", -1, &stmt, nil)
                == SQLITE_OK else {
            throw TableError.statement("point read failed")
        }
        guard sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient) == SQLITE_OK else {
            throw TableError.statement("point read bind failed")
        }
        switch sqlite3_step(stmt) {
        case SQLITE_DONE:
            return nil
        case SQLITE_ROW:
            let bytes = sqlite3_column_blob(stmt, 0)
            return bytes.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, 0))) } ?? Data()
        default:
            throw TableError.statement("point read interrupted")
        }
    }

    /// Write `put` and remove `delete` in one transaction.
    public func apply(put: [(key: String, value: Data)], delete: [String] = []) throws {
        guard !put.isEmpty || !delete.isEmpty else { return }
        try transaction {
            for row in put { try run("INSERT OR REPLACE INTO \(table) (key, value) VALUES (?, ?);", row.key, row.value) }
            for key in delete { try run("DELETE FROM \(table) WHERE key = ?;", key, nil) }
        }
    }

    /// Everything `body` writes commits together, once, when the outermost scope ends: one user action, one commit,
    /// where each `apply` on its own is a commit of its own (a full fsync at SQLite's default synchronous level).
    /// All or nothing: a throw out of the outermost scope rolls every write in it back. A nested scope (an `apply`
    /// inside the body, or another `transaction`) is a savepoint, so one that throws undoes only its own writes and
    /// leaves the enclosing scope to decide. Do not wait inside `body` on another thread's writes to this table.
    @discardableResult
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        access.lock()
        defer { access.unlock() }
        let outermost = depth == 0
        try exec(outermost ? "BEGIN IMMEDIATE;" : "SAVEPOINT kv;")
        depth += 1
        defer { depth -= 1 }
        do {
            let value = try body()
            try exec(outermost ? "COMMIT;" : "RELEASE kv;")
            return value
        } catch {
            if outermost {
                try? exec("ROLLBACK;")
            } else {
                try? exec("ROLLBACK TO kv;")
                try? exec("RELEASE kv;")
            }
            throw error
        }
    }

    /// Enqueue a transaction on the table's single writer. Callers update their in-memory model first, so UI
    /// publication is immediate while SQLite work remains ordered and outside the rendering turn.
    public func applyInBackground(put: [(key: String, value: Data)], delete: [String] = [], context: String) {
        guard !put.isEmpty || !delete.isEmpty else { return }
        writer.async { [self] in
            do {
                try apply(put: put, delete: delete)
            } catch {
                DenLog.shared.error(.library, "\(context) write failed: \(DenLog.errorClass(error))")
            }
        }
    }

    /// Every row gone.
    public func removeAll() throws {
        finishBackgroundWrites()
        access.lock()
        defer { access.unlock() }
        try exec("DELETE FROM \(table);")
    }

    /// Moves the write-ahead log into the database and empties it, so no older copy of a row is left there.
    public func truncateLog() throws {
        finishBackgroundWrites()
        access.lock()
        defer { access.unlock() }
        try exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    private func run(_ sql: String, _ key: String, _ value: Data?) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw TableError.statement(errorMessage) }
        sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
        if let value {
            _ = value.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(value.count), sqliteTransient) }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw TableError.statement(errorMessage) }
    }

    private func exec(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            defer { sqlite3_free(error) }
            throw TableError.statement(error.map { String(cString: $0) } ?? "exec failed")
        }
    }

    private var errorMessage: String { db.map { String(cString: sqlite3_errmsg($0)) } ?? "no database" }

    private func finishBackgroundWrites() {
        guard DispatchQueue.getSpecific(key: writerMarker) != true else { return }
        writer.sync {}
    }
}
