import Foundation
import Testing
@testable import DenKit

/// TRACK-01 P6 — deciding what a tracker REMOVED. Every test here is a way the naive version ("it's not in
/// the response, so delete it") destroys the user's library.
@Suite("WatchlistReconciler — removal safety")
struct WatchlistReconcilerTests {
    private func id(_ n: Int) -> MediaIdentifier { MediaIdentifier(n, .movie) }
    private func ids(_ ns: [Int]) -> Set<MediaIdentifier> { Set(ns.map(id)) }

    private func input(snapshots: [WatchlistReconciler.Snapshot],
                       lastSeen: [TrackerID: Set<MediaIdentifier>],
                       local: Set<MediaIdentifier>,
                       changed: Set<MediaIdentifier> = [],
                       max: Int = 20) -> WatchlistReconciler.Input {
        .init(snapshots: snapshots, lastSeen: lastSeen, locallyWatchlisted: local,
              locallyChangedSinceSync: changed, maxRemovals: max)
    }

    @Test("a title removed on a tracker is removed locally")
    func test_removesOnTransition() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: ids([1, 2]), isComplete: true)],
            lastSeen: [.other: ids([1, 2, 3])],
            local: ids([1, 2, 3])))
        #expect(outcome == .remove(ids([3])))
    }

    /// The failure that matters most: a fetch that errored or was skipped returns an empty list. Acting on it
    /// would delete the entire watchlist.
    @Test("an incomplete snapshot never removes anything, even when empty")
    func test_incompleteSnapshotIsInert() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .simkl, entries: [], isComplete: false)],
            lastSeen: [.simkl: ids([1, 2, 3])],
            local: ids([1, 2, 3])))
        #expect(outcome == .none)
    }

    @Test("with no snapshots at all, nothing is removed")
    func test_noSnapshots() {
        #expect(WatchlistReconciler.decide(input(snapshots: [], lastSeen: [.other: ids([1])],
                                                 local: ids([1]))) == .none)
    }

    /// Without a baseline we can't tell "removed" from "never there" — e.g. the first sync after connecting.
    @Test("no prior snapshot means no evidence, so no removal")
    func test_noBaseline() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: [], isComplete: true)],
            lastSeen: [:],
            local: ids([1, 2, 3])))
        #expect(outcome == .none)
    }

    @Test("a title still on another tracker is kept")
    func test_keptWhenStillOnAnotherTracker() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: ids([1]), isComplete: true),
                        .init(tracker: .simkl, entries: ids([1, 3]), isComplete: true)],
            lastSeen: [.other: ids([1, 3]), .simkl: ids([1, 3])],
            local: ids([1, 3])))
        #expect(outcome == .none, "removed on one tracker but deliberately kept on SIMKL")
    }

    @Test("a locally-watched title is never touched")
    func test_onlyWatchlistedRecords() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: [], isComplete: true)],
            lastSeen: [.other: ids([1, 2])],
            local: []))   // nothing is on the local watchlist — they're watched/rated/absent
        #expect(outcome == .none)
    }

    @Test("a newer local edit beats the tracker")
    func test_localChangeWins() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: ids([1]), isComplete: true)],
            lastSeen: [.other: ids([1, 2, 3])],
            local: ids([1, 2, 3]),
            changed: ids([2])))
        #expect(outcome == .remove(ids([3])), "2 was just re-added on the TV")
    }

    /// A remote account wipe, a bad response, or a token pointing at the wrong account. Refuse rather than
    /// mirror it — the user can still clear locally if they meant it.
    @Test("a mass removal is refused outright")
    func test_massRemovalRefused() {
        let all = ids(Array(0..<50))
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: [], isComplete: true)],
            lastSeen: [.other: all],
            local: all,
            max: 20))
        #expect(outcome == .refusedTooMany(50))
    }

    @Test("exactly at the cap still applies")
    func test_atCapApplies() {
        let all = ids(Array(0..<20))
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: [], isComplete: true)],
            lastSeen: [.other: all],
            local: all,
            max: 20))
        #expect(outcome == .remove(all))
    }

    @Test("an unchanged list removes nothing")
    func test_steadyState() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: ids([1, 2]), isComplete: true)],
            lastSeen: [.other: ids([1, 2])],
            local: ids([1, 2])))
        #expect(outcome == .none)
    }

    /// A title added on the phone and never seen before must not be mistaken for a removal.
    @Test("a newly added remote title is not a removal")
    func test_additionIsNotRemoval() {
        let outcome = WatchlistReconciler.decide(input(
            snapshots: [.init(tracker: .other, entries: ids([1, 2, 9]), isComplete: true)],
            lastSeen: [.other: ids([1, 2])],
            local: ids([1, 2])))
        #expect(outcome == .none)
    }
}
