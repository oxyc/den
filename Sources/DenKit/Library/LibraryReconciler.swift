import Foundation

/// Merges two versions of a library record (CC-13):
/// **per-field last-write-wins**, **max-progress-wins** for the resume point within one viewing, and
/// **tombstones** (a delete with a later stamp must never be resurrected by an
/// older edit). Pure + exhaustively tested — sync correctness lives here, not in
/// opaque framework merge (the SwiftData rejection rationale).
///
/// The synced state merges the same whichever side is which and however merges are grouped (commutative,
/// associative, idempotent), so two devices that saw the same edits in a different order agree. Exact stamp
/// ties break on the value rather than on the argument order.
public enum LibraryReconciler {
    public static func merge(_ lhs: LibraryRecord, _ rhs: LibraryRecord) -> LibraryRecord {
        precondition(lhs.id == rhs.id, "cannot merge different identities")
        var result = lhs

        result.status = lww(lhs.status, rhs.status) { WatchStatus.allCases.firstIndex(of: $0)! }
        result.reaction = lww(lhs.reaction, rhs.reaction) { $0.map { Reaction.allCases.firstIndex(of: $0)! + 1 } ?? 0 }
        // An exact tie between a delete and an edit keeps the delete: an absence must never resurrect.
        result.isDeleted = lww(lhs.isDeleted, rhs.isDeleted) { $0 ? 1 : 0 }

        // Resume point: a later viewing replaces an earlier one outright (an un-watch or a replay reset it).
        // Within one viewing the highest progress wins (you watched further on some device), then the later
        // stamp, then the later position. `timeSeconds` and explicit playback state ride with the winner.
        let resume = resumeOrder(lhs).lexicographicallyPrecedes(resumeOrder(rhs)) ? rhs : lhs
        result.viewing = resume.viewing
        result.progress = resume.progress
        result.timeSeconds = resume.timeSeconds
        result.playing = resume.playing

        // Additive metadata.
        result.addedAt = Swift.min(lhs.addedAt, rhs.addedAt)
        result.watchedAt = [lhs.watchedAt, rhs.watchedAt].compactMap { $0 }.min()
        result.schemaVersion = Swift.max(lhs.schemaVersion, rhs.schemaVersion)

        // Display cache: not synced state, and not order-independent — `rhs` is the incoming write, which is how
        // a fresh TMDB hydration replaces a stale poster. Prefer any non-empty value.
        result.title = rhs.title.isEmpty ? lhs.title : rhs.title
        result.posterPath = rhs.posterPath ?? lhs.posterPath
        result.year = rhs.year ?? lhs.year
        result.genreIDs = rhs.genreIDs.isEmpty ? lhs.genreIDs : rhs.genreIDs
        result.voteAverage = rhs.voteAverage ?? lhs.voteAverage
        result.displayCheckedAt = [lhs.displayCheckedAt, rhs.displayCheckedAt].compactMap { $0 }.max()
        return result
    }

    /// Later stamp wins; an exact tie goes to the higher `rank`, so the result doesn't depend on argument order.
    private static func lww<T>(_ lhs: Stamped<T>, _ rhs: Stamped<T>, rank: (T) -> Int) -> Stamped<T> {
        (rhs.at, rank(rhs.value)) > (lhs.at, rank(lhs.value)) ? rhs : lhs
    }

    /// The order resume points compete in. The last element only separates a missing `viewing` from an explicit
    /// first one, which mean the same, so equal keys are equal resume points.
    private static func resumeOrder(_ record: LibraryRecord) -> [Double] {
        [Double(record.viewing ?? 0), record.progress.value, record.progress.at.timeIntervalSinceReferenceDate,
         record.timeSeconds ?? -1, record.viewing == nil ? 0 : 1]
    }
}
