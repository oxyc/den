import Foundation

extension LibraryLog {
    /// Which field of a staged row disagrees with the row as last seen.
    ///
    /// The push stages the whole library on every sync, and a row that agrees with the row already in the log
    /// costs nothing while one that differs costs a merge across the Rust boundary. A device idling at thousands
    /// of merges a minute is therefore re-deriving rows that did not move — and the only way to tell that from a
    /// genuine local edit is to name the field that disagrees.
    static func difference(_ seen: WireRow, _ local: WireRow) -> String {
        switch (seen, local) {
        case (.title(let a), .title(let b)):
            return first(of: [
                ("schema", a.schema != b.schema), ("status", a.status != b.status),
                ("resume", a.resume != b.resume), ("reaction", a.reaction != b.reaction),
                ("deleted", a.deleted != b.deleted), ("dismissed", a.dismissed != b.dismissed),
                ("episodesReset", a.episodesReset != b.episodesReset), ("addedAt", a.addedAt != b.addedAt),
                ("watchedAt", a.watchedAt != b.watchedAt),
            ])
        case (.episode(let a), .episode(let b)):
            return first(of: [
                ("ep.schema", a.schema != b.schema), ("ep.value", a.progress.value != b.progress.value),
                ("ep.stamp", a.progress.at != b.progress.at),
                ("ep.viewing", a.progress.viewing != b.progress.viewing),
                ("ep.seconds", a.progress.seconds != b.progress.seconds),
            ])
        case (.settings(let a), .settings(let b)):
            return a.schema != b.schema ? "set.schema" : "set.values"
        case (.document(let a), .document(let b)):
            // A v4 library holds documents alone, so naming none of their fields left every differing row reading
            // as "row kind changed". The first top-level field that differs, by name.
            let field = Set(a.body.keys).union(b.body.keys).sorted().first { a.body[$0] != b.body[$0] }
            return "doc.\(field ?? "unknown fields only")"
        default:
            return "row kind changed"
        }
    }

    /// The first field that disagrees, or the catch-all when every named field matches and only fields this
    /// build does not know about are left.
    private static func first(of fields: [(String, Bool)]) -> String {
        fields.first { $0.1 }?.0 ?? "unknown fields only"
    }
}
