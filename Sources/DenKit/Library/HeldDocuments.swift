import DenCore
import Foundation

/// The library's v4 documents as den-core holds them (`LibraryColumns`): each read from its plaintext once, and the
/// writes staged on them in den-core, which answers with each changed document's name and plaintext to seal, never the
/// document itself. It holds what the log holds plus the writes a push has staged and not yet had answered; the log
/// puts a document it remembers back here when den-core holds another version of it (`LibraryLog.remember`).
///
/// Used only inside the `LibraryLog` actor. Every call is metered as `SyncCore.evaluate` meters its own.
final class HeldDocuments: @unchecked Sendable {
    private var columns = LibraryColumns()

    /// What a batch of writes or a merge did: each changed document's plaintext as `doc_encode` makes it, the
    /// documents over the cap (the version held before stands), and per write `changed`, `unchanged`, `not_newer` or
    /// `apply_write`'s refusal code.
    struct Applied {
        var documents: [(name: String, plaintext: Data)]
        var tooLarge: [String]
        var outcomes: [String]
    }

    /// Drop every document: another store's generation starts from nothing.
    func reset() {
        columns = LibraryColumns()
    }

    var count: Int { Int(columns.len()) }

    /// Hold each document of `texts` (JSON), replacing a version held. den-core reads a batch whole, so one it cannot
    /// read refuses the batch; each is then held on its own, and the indices of those refused are returned.
    @discardableResult
    func upsert(_ texts: [String]) -> [Int] {
        guard !texts.isEmpty else { return [] }
        let batch = "[" + texts.joined(separator: ",") + "]"
        do {
            _ = try SyncCore.metered("columns_upsert", sent: batch.utf8.count) {
                try columns.upsert(documents: batch)
            } received: { _ in 0 }
            return []
        } catch {
            return texts.indices.filter { index in
                (try? columns.upsert(documents: "[" + texts[index] + "]")) == nil
            }
        }
    }

    /// `doc_decode` of one row's plaintext, the document held here: the envelope without the document.
    func decode(_ plaintext: Data, expected: String?) throws -> SyncCore.Decoded {
        let answer = SyncCore.metered("columns_decode", sent: plaintext.count) {
            columns.decode(plaintext: plaintext, expected: expected)
        } received: { $0.utf8.count }
        return try SyncCore.decodeReply(answer)
    }

    /// The held document's JSON, as den-core holds it.
    func text(_ name: String) -> String? {
        SyncCore.metered("columns_document", sent: name.utf8.count) {
            columns.document(name: name)
        } received: { $0?.utf8.count ?? 0 }
    }

    func remove(_ name: String) {
        _ = columns.remove(name: name)
    }

    /// `apply_write` of each `{target, write, if_newer?}` of `writes` (a JSON array) in order over the held documents,
    /// as a write: a refused write changes nothing and the rest still apply.
    func applyBatch(_ writes: String, now: Date) throws -> Applied {
        try applied(SyncCore.metered("columns_apply_batch", sent: writes.utf8.count) {
            try columns.applyBatch(writes: writes, now: TitleRow.milliseconds(now), atomic: false)
        } received: { Self.bytes($0) })
    }

    /// `doc_merge` of `text` (a document's JSON) with the held version of it, held.
    func merge(_ text: String) throws -> Applied {
        try applied(SyncCore.metered("columns_merge", sent: text.utf8.count) {
            try columns.merge(document: text)
        } received: { Self.bytes($0) })
    }

    /// `pending_targets_v4` over the held documents for one account's `deliver` facts.
    func pending(deliver: String, now: Date) throws -> SyncCore.PendingV4 {
        let answer = try SyncCore.metered("columns_pending", sent: deliver.utf8.count) {
            try columns.pending(deliver: deliver, now: TitleRow.milliseconds(now))
        } received: { $0.utf8.count }
        return try JSONDecoder().decode(SyncCore.PendingV4.self, from: Data(answer.utf8))
    }

    /// When an answer read from the held documents at `now` may next change with no write: the earliest time a stamp
    /// or play now more than a day ahead stops being so. Nil when nothing held is ahead.
    func reconsiderAt(now: Date) -> Date? {
        let answer = SyncCore.metered("columns_newest", sent: 8) {
            columns.newest(now: TitleRow.milliseconds(now))
        } received: { _ in 32 }
        guard let at = answer.numbers(name: "reconsider.at")?.first, at.isFinite else { return nil }
        return TitleRow.date(Int64(at))
    }

    private func applied(_ answer: AppliedWrites) -> Applied {
        Applied(documents: answer.documents.map { ($0.name, $0.plaintext) }, tooLarge: answer.tooLarge,
                outcomes: answer.outcomes)
    }

    private static func bytes(_ answer: AppliedWrites) -> Int {
        answer.documents.reduce(0) { $0 + $1.name.utf8.count + $1.plaintext.count }
            + answer.outcomes.reduce(0) { $0 + $1.utf8.count }
    }
}
