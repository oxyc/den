import Foundation

/// Thin typed adapters over den-core's persistent source/profile snapshot digest operation.
enum ProfilesSnapshotDigests {
    struct SequencedRow: Equatable, Sendable {
        let k: String
        let seq: Int
        let v: String

        var json: JSONValue {
            .object(["k": .string(k), "seq": .number(Double(seq)), "v": .string(v)])
        }
    }

    static func source(libraryID: String, generation: Int, base: Int, wireMin: Int,
                       rows: [SequencedRow]) throws -> String {
        try SyncCore.profilesSnapshotDigest(.source, input: .object([
            "libraryId": .string(libraryID),
            "generation": .number(Double(generation)),
            "base": .number(Double(base)),
            "wireMin": .number(Double(wireMin)),
            "rows": .array(rows.map(\.json)),
        ]))
    }

    static func owner(libraryID: String, base: Int, wireMin: Int,
                      rows: [SequencedRow]) throws -> String {
        try SyncCore.profilesSnapshotDigest(.owner, input: .object([
            "libraryId": .string(libraryID),
            "base": .number(Double(base)),
            "wireMin": .number(Double(wireMin)),
            "rows": .array(rows.map(\.json)),
        ]))
    }
}
