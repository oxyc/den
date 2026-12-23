import Foundation

/// The library v4 ops (den-spec wire/library-v4.md §14). Every rule — decoding, merging, writing, deciding and the
/// current document format — is den-core's; these only carry JSON across the boundary.
extension SyncCore {
    static func milliseconds(_ date: Date) -> JSONValue {
        .number((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// What `doc_decode` made of a row's opened plaintext (§4).
    struct Decoded: Decodable {
        struct Dropped: Decodable { let part: String?; let reason: String? }
        /// `document`, `newer`, `row` or `unreadable`.
        let status: String
        let reason: String?
        let name: String?
        let document: JSONValue?
        let row: JSONValue?
        let legacy: Bool?
        let dropped: [Dropped]?
    }

    static func docDecode(_ plaintext: Data) throws -> Decoded {
        try call(["op": .string("doc_decode"), "plaintext": .string(plaintext.base64EncodedString())])
    }

    /// A document's plaintext, or nil when it is over the cap: 224 KiB sealed for a §8 write, else 256 KiB (§4).
    static func docEncode(_ document: JSONValue, write: Bool) throws -> Data? {
        struct Encoded: Decodable { let plaintext: String?; let tooLarge: Bool?
            enum CodingKeys: String, CodingKey { case plaintext; case tooLarge = "too_large" } }
        let encoded: Encoded = try call(["op": .string("doc_encode"), "document": document, "write": .bool(write)])
        guard encoded.tooLarge != true, let text = encoded.plaintext else { return nil }
        guard let data = LibraryWire.fromBase64url(text) else { throw Failure.protocolMismatch }
        return data
    }

    static func docName(_ document: JSONValue) throws -> String {
        try call(["op": .string("doc_name"), "document": document])
    }

    static func docMerge(_ lhs: JSONValue, _ rhs: JSONValue) throws -> JSONValue {
        try call(["op": .string("doc_merge"), "a": lhs, "b": rhs])
    }

    /// v3 §5's episode state, read from the series' title document and the season document (§7).
    static func episodeState(title: JSONValue?, season: JSONValue?, episode: String,
                             now: Date = Date()) throws -> EpisodeProjection {
        try call(["op": .string("episode_state_v4"), "title": title ?? .null, "season": season ?? .null,
                  "episode": .string(episode), "now": milliseconds(now)])
    }

    /// Every canonical episode register in one season, derived with the same clock and covering resets.
    static func seasonState(title: JSONValue?, season: JSONValue?,
                            now: Date = Date()) throws -> [String: EpisodeProjection] {
        try call(["op": .string("season_state_v4"), "title": title ?? .null, "season": season ?? .null,
                  "now": milliseconds(now)])
    }

    struct PendingV4: Decodable {
        struct Settle: Decodable { let document: String; let key: String; let builtFrom: JSONValue
            enum CodingKeys: String, CodingKey { case document, key; case builtFrom = "built_from" } }
        struct Held: Decodable { let document: String?; let key: String?; let reason: String? }
        let commands: [JSONValue]
        let settle: [Settle]
        let held: [Held]
        let greatestEpoch: Int
        /// `{"held": <stamp>}` when the removals latch closes in this pass (v4 §9).
        let removals: JSONValue?
        /// The stamp an approval of the removals held now writes (v4 §9).
        let approval: JSONValue?
        /// The account's unverified epochs after this read; absent from a den-core that doesn't compute them.
        let unverified: [Int]?
        enum CodingKeys: String, CodingKey {
            case commands, settle, held, removals, approval, unverified; case greatestEpoch = "greatest_epoch"
        }
    }

    /// §9 *Pending*: the account's commands, silent settles and held targets on the documents read to the head.
    static func pendingTargets(documents: [JSONValue], deliver: JSONValue, now: Date = Date()) throws -> PendingV4 {
        try call(["op": .string("pending_targets_v4"), "documents": .array(documents), "deliver": deliver,
                  "now": milliseconds(now)])
    }

    /// §9's settle: the entry `outcome` makes of `builtFrom`, replacing `entry`; nil settles nothing.
    static func settle(outcome: JSONValue, builtFrom: JSONValue, order: JSONValue, entry: JSONValue?) throws -> JSONValue? {
        let out: JSONValue = try call(["op": .string("settle_v4"), "outcome": outcome, "built_from": builtFrom,
                                       "order": order, "entry": entry ?? .null])
        return out == .null ? nil : out
    }

    struct DeliveryWrite: Decodable {
        let document: JSONValue
        let accepted: Int
    }

    /// §9 *Fit before sending*: the delivery document after `commands` (`{key, settle}`), in order, with every
    /// command from the first that no longer fits at 256 KiB held.
    static func deliveryWrite(document: JSONValue?, identity: JSONValue, commands: [JSONValue]) throws -> DeliveryWrite {
        try call(["op": .string("delivery_write"), "document": document ?? .null, "identity": identity,
                  "commands": .array(commands)])
    }

    struct CompactionVerdict: Decodable { let compact: Bool; let reason: String? }

    /// §4's compaction guard: whether a compaction may remove `unreadable` of the `rows` read through its base.
    static func compactionGuard(unreadable: Int, rows: Int) throws -> CompactionVerdict {
        try call(["op": .string("compaction_guard"), "unreadable": .number(Double(unreadable)),
                  "rows": .number(Double(rows))])
    }

}
