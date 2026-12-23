import Foundation
import Testing
@testable import DenKit

/// `DefaultsTrackerListSnapshotStore` — the watchlist baseline a later pull is compared against, which has to
/// survive a relaunch because the removal it detects usually happened on a phone while the TV was off.
@Suite("Tracker watchlist snapshot store")
struct TrackerListSnapshotStoreTests {
    private func defaults() -> UserDefaults {
        let suite = "den.test.snapshots.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("a snapshot survives a new store over the same defaults, kept apart per tracker")
    func test_roundTripPerTracker() {
        let defaults = defaults()
        let ids: Set<MediaIdentifier> = [MediaIdentifier(550, .movie), MediaIdentifier(1438, .tv)]
        DefaultsTrackerListSnapshotStore(defaults: defaults).setSnapshot(ids, for: .simkl)
        let reopened = DefaultsTrackerListSnapshotStore(defaults: defaults)
        #expect(reopened.snapshot(for: .simkl) == ids)
        #expect(reopened.snapshot(for: .other).isEmpty, "one tracker's baseline is not another's")
    }

    @Test("stored as sorted, legible type:id strings, and replaced whole on the next write")
    func test_storedForm() {
        let defaults = defaults()
        let store = DefaultsTrackerListSnapshotStore(defaults: defaults)
        store.setSnapshot([MediaIdentifier(1438, .tv), MediaIdentifier(550, .movie)], for: .other)
        #expect(defaults.stringArray(forKey: "den.trackerWatchlist.other") == ["movie:550", "tv:1438"])
        store.setSnapshot([MediaIdentifier(7, .movie)], for: .other)
        #expect(store.snapshot(for: .other) == [MediaIdentifier(7, .movie)])
    }

    @Test("an entry that does not parse is skipped, not a reason to lose the rest")
    func test_malformedEntries() {
        let defaults = defaults()
        defaults.set(["movie:550", "show:3", "tv:abc", "tv", "tv:1:2", "tv:1438"],
                     forKey: "den.trackerWatchlist.simkl")
        #expect(DefaultsTrackerListSnapshotStore(defaults: defaults).snapshot(for: .simkl)
                == [MediaIdentifier(550, .movie), MediaIdentifier(1438, .tv)])
    }
}
