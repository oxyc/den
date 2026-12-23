import Foundation

/// Decides which watchlist titles a tracker has REMOVED, for the pull direction of sync (TRACK-01 P6).
///
/// Adding from a pull is safe — a wrong add costs the user one tap. Removing is not: a bad decision here
/// deletes their library, and no undo exists in this app or on the tracker. The whole design therefore rests on
/// one rule: **absence is not evidence.** A title missing from a fetch could mean removed, or could mean the
/// fetch failed, was a delta, or covered a different window. Only a *transition* — present in the last
/// snapshot, absent now, from a tracker that enumerated its whole list — counts.
///
/// Pure and synchronous so every guard is directly testable; the caller owns I/O and persistence.
public enum WatchlistReconciler {
    /// One tracker's watchlist as of this cycle.
    public struct Snapshot: Sendable, Equatable {
        public let tracker: TrackerID
        public let entries: Set<MediaIdentifier>
        /// Whether this tracker actually enumerated its FULL list this cycle. False for a delta, a
        /// short-circuited fetch, or a failure — in which case `entries` says nothing about what's absent.
        /// SIMKL skips a fetch entirely when `/activities` reports the category unchanged, and that empty
        /// result must never read as "the user cleared their watchlist".
        public let isComplete: Bool

        public init(tracker: TrackerID, entries: Set<MediaIdentifier>, isComplete: Bool) {
            self.tracker = tracker
            self.entries = entries
            self.isComplete = isComplete
        }
    }

    public struct Input: Sendable {
        public let snapshots: [Snapshot]
        /// What each tracker reported last time it was complete. A title has to have been SEEN to count as
        /// removed — that's what turns absence into a transition.
        public let lastSeen: [TrackerID: Set<MediaIdentifier>]
        /// Titles currently on the local watchlist. Nothing else is ever touched: a watched title, a rated
        /// one, or a local tombstone is out of scope.
        public let locallyWatchlisted: Set<MediaIdentifier>
        /// Titles the user changed locally since the last sync — their intent is newer than the tracker's.
        public let locallyChangedSinceSync: Set<MediaIdentifier>
        /// Refuse to act at all beyond this many removals in one cycle.
        public let maxRemovals: Int

        public init(snapshots: [Snapshot], lastSeen: [TrackerID: Set<MediaIdentifier>],
                    locallyWatchlisted: Set<MediaIdentifier>,
                    locallyChangedSinceSync: Set<MediaIdentifier> = [],
                    maxRemovals: Int = 20) {
            self.snapshots = snapshots
            self.lastSeen = lastSeen
            self.locallyWatchlisted = locallyWatchlisted
            self.locallyChangedSinceSync = locallyChangedSinceSync
            self.maxRemovals = maxRemovals
        }
    }

    public enum Outcome: Sendable, Equatable {
        case remove(Set<MediaIdentifier>)
        /// Nothing to do, or nothing trustworthy to act on.
        case none
        /// More removals than `maxRemovals` — treated as a bad fetch or a wiped remote account rather than
        /// intent, so NOTHING is removed. The caller should surface this; it's the one case where the user
        /// might genuinely have cleared a big list and has to do it locally too.
        case refusedTooMany(Int)
    }

    public static func decide(_ input: Input) -> Outcome {
        // Only trackers that enumerated their whole list can testify about what's missing.
        let complete = input.snapshots.filter(\.isComplete)
        guard !complete.isEmpty else { return .none }

        // Still on ANY complete tracker → not removed. Keeps a title that the user removed from one tracker
        // but deliberately kept on another.
        let stillPresent = complete.reduce(into: Set<MediaIdentifier>()) { $0.formUnion($1.entries) }

        // The transition: was in this tracker's last snapshot, isn't now.
        var candidates = Set<MediaIdentifier>()
        for snapshot in complete {
            guard let seen = input.lastSeen[snapshot.tracker] else { continue }   // no baseline → no evidence
            candidates.formUnion(seen.subtracting(snapshot.entries))
        }

        candidates.subtract(stillPresent)
        candidates.formIntersection(input.locallyWatchlisted)   // never touch watched/rated/other records
        candidates.subtract(input.locallyChangedSinceSync)      // a newer local edit wins

        if candidates.isEmpty { return .none }
        if candidates.count > input.maxRemovals { return .refusedTooMany(candidates.count) }
        return .remove(candidates)
    }
}
