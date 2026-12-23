import Foundation

/// Remembers what each tracker last reported on its watchlist, so a later pull can tell "the user removed
/// this" from "this fetch didn't mention it" (see `WatchlistReconciler`).
///
/// Persisted because the comparison has to survive relaunches — the removal usually happens on a phone while
/// the TV is off, so the baseline is almost always from a previous run.
public protocol TrackerListSnapshotStore: Sendable {
    func snapshot(for tracker: TrackerID) -> Set<MediaIdentifier>
    func setSnapshot(_ ids: Set<MediaIdentifier>, for tracker: TrackerID)
}

/// `UserDefaults`-backed, storing ids as `"movie:550"` strings — small (a watchlist is hundreds of entries at
/// most) and legible in a defaults dump when debugging a sync.
public struct DefaultsTrackerListSnapshotStore: TrackerListSnapshotStore, @unchecked Sendable {
    // `UserDefaults` isn't `Sendable` but is documented thread-safe; this holds no other state.
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ tracker: TrackerID) -> String { "den.trackerWatchlist.\(tracker.rawValue)" }

    public func snapshot(for tracker: TrackerID) -> Set<MediaIdentifier> {
        Set((defaults.stringArray(forKey: key(tracker)) ?? []).compactMap(Self.decode))
    }

    public func setSnapshot(_ ids: Set<MediaIdentifier>, for tracker: TrackerID) {
        defaults.set(ids.map(Self.encode).sorted(), forKey: key(tracker))   // sorted: stable across writes
    }

    static func encode(_ id: MediaIdentifier) -> String { "\(id.mediaType.rawValue):\(id.id.rawValue)" }

    static func decode(_ raw: String) -> MediaIdentifier? {
        let parts = raw.split(separator: ":")
        guard parts.count == 2, let type = MediaType(rawValue: String(parts[0])),
              let value = Int(parts[1]) else { return nil }
        return MediaIdentifier(value, type)
    }
}
