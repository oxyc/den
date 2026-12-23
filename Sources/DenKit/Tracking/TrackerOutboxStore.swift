import Foundation

/// Row-wise durable receipts, not an ever-growing preferences blob. The lock confines SQLite access
/// across the app's initialization thread and the outbox actor; writes are a single transaction.
public final class TrackerOutboxStore: @unchecked Sendable {
    private let lock = NSLock()
    private let table: KeyValueTable
    private var saved: [String: Data]

    /// The one row every receipt lives in, rather than a row per delivered event.
    private static let receiptsKey = "receipts"

    /// `legacy` is the queue an older build kept in UserDefaults. It is read only for the one-time move into this
    /// table: that blob is never removed, and decoding it on every launch cost the main thread for nothing.
    public init(path: String, legacy: @autoclosure () -> [PendingPush] = []) throws {
        table = try KeyValueTable(path: path, table: "tracker_outbox")
        saved = try table.readAll()
        if saved["migrated"] == nil {
            var unencoded: EncodedReceipts?
            let encoded = try Self.encode(legacy(), reusing: &unencoded)
            try table.apply(put: encoded.map { (key: $0.key, value: $0.value) } + [(key: "migrated", value: Data([1]))])
            saved.merge(encoded) { a, _ in a }
            saved["migrated"] = Data([1])
        }
    }

    public static func openDefault(legacy: @autoclosure () -> [PendingPush]) throws -> TrackerOutboxStore {
        for directory in [FileManager.SearchPathDirectory.applicationSupportDirectory, .cachesDirectory] {
            guard let url = try? FileManager.default.url(for: directory, in: .userDomainMask, appropriateFor: nil, create: true) else { continue }
            let path = url.appendingPathComponent("den-tracker-outbox.sqlite").path
            let exists = FileManager.default.fileExists(atPath: path)
            do { return try TrackerOutboxStore(path: path, legacy: legacy()) } catch { if exists { throw error } }
        }
        throw LibraryStoreError()
    }

    public func load() throws -> [PendingPush] {
        lock.lock(); defer { lock.unlock() }
        var pushes: [PendingPush] = []
        for (key, value) in saved where key != "migrated" {
            guard key != Self.receiptsKey else {
                if let ids = try? JSONDecoder().decode([String].self, from: value) {
                    pushes += ids.map(PendingPush.receipt(eventID:))
                } else {
                    pushes += try JSONDecoder().decode([PendingPush].self, from: value)
                }
                continue
            }
            // A build before receipts were compacted wrote each one as a whole push; it still reads back, and
            // the next save folds it into the row above.
            pushes.append(try JSONDecoder().decode(PendingPush.self, from: value))
        }
        return pushes
    }

    public func save(_ pushes: [PendingPush]) throws {
        lock.lock(); defer { lock.unlock() }
        var encoded = try Self.encode(pushes, reusing: &encodedReceipts)
        encoded["migrated"] = Data([1])
        try table.apply(put: encoded.filter { saved[$0.key] != $0.value }.map { (key: $0.key, value: $0.value) },
                        delete: saved.keys.filter { encoded[$0] == nil })
        saved = encoded
    }

    /// The receipts row as last encoded, with the receipts it was encoded from.
    private struct EncodedReceipts {
        var receipts: [PendingPush]
        var data: Data
    }
    private var encodedReceipts: EncodedReceipts?

    /// Outgoing work as a row each; every receipt as event ids in a single row.
    ///
    /// A receipt can never be dropped — the id it carries is regenerated from the library row it came from on
    /// every reconciliation, so forgetting one delivers its push a second time — but it need not cost a durable
    /// row and a JSON encode per event ever delivered, which is what made a months-old queue slow to save. Only
    /// the id is kept, sorted, so an unchanged set encodes to the same bytes and `save` writes nothing for it.
    /// Nor is an unchanged set encoded again: a save that only moves outgoing work reuses the last receipts row.
    private static func encode(_ pushes: [PendingPush], reusing previous: inout EncodedReceipts?) throws -> [String: Data] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var rows: [String: Data] = [:]
        var receipts: [PendingPush] = []
        for push in pushes {
            if push.completed == true, push.eventID != nil {
                receipts.append(PendingPush.receipt(from: push))
                continue
            }
            let key = push.eventID.map { "event:" + $0 } ?? "legacy:\(push.axisKey):\(push.at.timeIntervalSince1970)"
            rows[key] = try encoder.encode(push)
        }
        if !receipts.isEmpty {
            receipts.sort { ($0.eventID ?? "") < ($1.eventID ?? "") }
            if let previous, previous.receipts == receipts {
                rows[receiptsKey] = previous.data
            } else {
                let data = try encoder.encode(receipts)
                previous = EncodedReceipts(receipts: receipts, data: data)
                rows[receiptsKey] = data
            }
        }
        return rows
    }
}
