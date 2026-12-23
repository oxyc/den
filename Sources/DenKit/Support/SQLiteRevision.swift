import Foundation
import SQLite3

/// A revision a SQLite file keeps for itself: a counter that triggers move inside the very transaction of every insert,
/// update or delete on the tracked tables, whichever connection or process makes it. A crash cannot leave a write
/// without its move, and the value survives relaunch, so a reader in a later launch can tell whether the content is
/// the content it saw. The counter starts at a random value, so a file created again never repeats the numbers of
/// the file it replaced.
enum SQLiteRevision {
    /// The statements that create `<name>_revision` and the triggers on `tables`. Each is idempotent.
    static func schema(name: String, tracking tables: [String]) -> [String] {
        let meta = "\(name)_revision"
        var statements = [
            "CREATE TABLE IF NOT EXISTS \(meta) (id INTEGER PRIMARY KEY CHECK (id = 0), rev INTEGER NOT NULL);",
            "INSERT OR IGNORE INTO \(meta) (id, rev) VALUES (0, \(Int.random(in: 1...(1 << 52))));",
        ]
        for table in tables {
            for event in ["INSERT", "UPDATE", "DELETE"] {
                statements.append("""
                    CREATE TRIGGER IF NOT EXISTS \(table)_\(event.lowercased())_revision AFTER \(event) ON \(table) \
                    BEGIN UPDATE \(meta) SET rev = rev + 1 WHERE id = 0; END;
                    """)
            }
        }
        return statements
    }

    /// The counter as committed; nil when it cannot be read.
    static func read(_ db: OpaquePointer?, name: String) -> Int? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT rev FROM \(name)_revision WHERE id = 0;", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }
}
