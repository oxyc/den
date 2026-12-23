import Foundation
import Testing
@testable import DenKit

@Suite("WatchSync / trackers (TRACK-01)")
struct WatchSyncTests {
    private final class TrackerIdentityState: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = "first-account"

        var value: String {
            lock.lock(); defer { lock.unlock() }
            return stored
        }

        func replace() {
            lock.lock(); defer { lock.unlock() }
            stored = "second-account"
        }
    }

    private actor PullCalls {
        var snapshots = 0
        var legacyPulls = 0
        func snapshot() { snapshots += 1 }
        func legacy() { legacyPulls += 1 }
    }

    private struct SnapshotTracker: WatchTracker {
        let id: TrackerID
        let value: TrackerJournalSnapshot
        let calls: PullCalls
        var fails = false

        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            await calls.snapshot()
            if fails { throw LibraryStoreError() }
            return value
        }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pullWatchedMovies(since: Date?) async -> [WatchedMark] { await calls.legacy(); return [] }
        func pullWatchedEpisodes(since: Date?) async -> [WatchedMark] { await calls.legacy(); return [] }
        func pullWatchedShows(since: Date?) async -> [WatchedMark] { await calls.legacy(); return [] }
        func pullWatchlist(since: Date?) async -> [WatchlistEntry] { await calls.legacy(); return [] }
        func pullRatings(since: Date?) async -> [RatingChange] { await calls.legacy(); return [] }
    }

    private struct AccountChangingTracker: WatchTracker {
        let id = TrackerID.other
        let value: TrackerJournalSnapshot
        let identity: TrackerIdentityState

        var deliveryIdentity: String? { identity.value }
        func journalSnapshot() async throws -> TrackerJournalSnapshot {
            identity.replace()
            return value
        }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
    }

    private func snapshot() -> TrackerJournalSnapshot {
        let at = Date(timeIntervalSince1970: 100)
        return TrackerJournalSnapshot(
            watched: [
                WatchedMark(item: TrackedItem(id: MediaIdentifier(1, .movie)), watchedAt: at),
                WatchedMark(item: TrackedItem(id: MediaIdentifier(2, .tv)), watchedAt: at),
                WatchedMark(item: TrackedItem(id: MediaIdentifier(2, .tv), season: 1, episode: 3), watchedAt: at),
            ],
            watchlist: [WatchlistEntry(id: MediaIdentifier(3, .movie), addedAt: at)],
            ratings: [RatingChange(id: MediaIdentifier(4, .movie), rating: 9, ratedAt: at)],
            episodesComplete: true)
    }

    @Test("one journal snapshot supplies every foreground category")
    func test_snapshotSuppliesEveryCategoryOnce() async {
        let calls = PullCalls()
        let result = await WatchSync([SnapshotTracker(id: .other, value: snapshot(), calls: calls)]).pullSnapshots()

        #expect(await calls.snapshots == 1)
        #expect(await calls.legacyPulls == 0, "the foreground path never falls back to category pulls")
        #expect(result.watchedMovies.map(\.item.id) == [MediaIdentifier(1, .movie)])
        #expect(result.watchedShows.map(\.item.id) == [MediaIdentifier(2, .tv)])
        #expect(result.watchedEpisodes.map(\.item.episode) == [3])
        #expect(result.watchlist.map(\.id) == [MediaIdentifier(3, .movie)])
        #expect(result.ratings.map(\.rating) == [9])
        #expect(result.successfulTrackers == [.other])
        #expect(result.failedTrackers.isEmpty)
        #expect(result.watchlistSnapshots == [
            .init(tracker: .other, entries: [MediaIdentifier(3, .movie)], isComplete: true),
        ])
    }

    @Test("one tracker can fail without discarding another tracker's snapshot")
    func test_partialSnapshotFailure() async {
        let goodCalls = PullCalls(), badCalls = PullCalls()
        let result = await WatchSync([
            SnapshotTracker(id: .other, value: snapshot(), calls: goodCalls),
            SnapshotTracker(id: .simkl, value: snapshot(), calls: badCalls, fails: true),
        ]).pullSnapshots()

        #expect(await goodCalls.snapshots == 1)
        #expect(await badCalls.snapshots == 1)
        #expect(result.successfulTrackers == [.other])
        #expect(result.failedTrackers == [.simkl])
        #expect(result.watchedMovies.map(\.item.id) == [MediaIdentifier(1, .movie)])
        #expect(result.watchlistSnapshots.contains {
            $0.tracker == .simkl && !$0.isComplete && $0.entries.isEmpty
        }, "a failed tracker cannot replace its authoritative removal baseline")
    }

    @Test("an account replacement in flight cannot import the old account or advance the new one")
    func test_accountReplacementRejectsSnapshot() async {
        let identity = TrackerIdentityState()
        let result = await WatchSync([
            AccountChangingTracker(value: snapshot(), identity: identity),
        ]).pullSnapshots()

        #expect(result.successfulTrackers.isEmpty)
        #expect(result.failedTrackers == [.other])
        #expect(result.watchedMovies.isEmpty)
        #expect(result.watchlistSnapshots == [
            .init(tracker: .other, entries: [], isComplete: false),
        ])
    }

    /// One recorded scrobble call.
    private struct ScrobbleCall {
        let action: ScrobbleAction
        let item: TrackedItem
        let progress: Double
    }

    /// Records what it was asked to scrobble, to prove fan-out + item plumbing.
    private final class SpyTracker: WatchTracker, @unchecked Sendable {
        let id: TrackerID = .other
        private(set) var calls: [ScrobbleCall] = []
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {
            calls.append(ScrobbleCall(action: action, item: item, progress: progress))
        }
    }

    @Test("the vended scrobbler fans a title's events out to every tracker")
    func test_fanout() async {
        let a = SpyTracker(), b = SpyTracker()
        let scrobbler = WatchSync([a, b]).scrobbler(for: MediaIdentifier(550, .movie))
        await scrobbler.scrobble(.start, progress: 12)
        #expect(a.calls.count == 1)
        #expect(b.calls.count == 1)
        #expect(a.calls.first?.item.id == MediaIdentifier(550, .movie))
        #expect(a.calls.first?.progress == 12)
    }

    @Test("a ready build never lets an 80%-plus stop create tracker history ahead of its library batch")
    func test_readyStopBecomesPause() async {
        let tracker = SpyTracker()
        let scrobbler = WatchSync([tracker]).scrobbler(for: MediaIdentifier(550, .movie))
        await scrobbler.scrobble(.stop, progress: 79)
        await scrobbler.scrobble(.stop, progress: 80)
        #expect(tracker.calls.map(\.action) == [.stop, .pause])
    }

    @Test("tracker timestamps parse in all three shapes trackers send, and the one we send round-trips")
    func test_trackerDate_shapes() {
        let expected = Date(timeIntervalSince1970: 1_413_046_854)   // 2014-10-11T17:00:54Z
        #expect(TrackerDate.parse("2014-10-11T17:00:54.000Z") == expected)
        #expect(TrackerDate.parse("2014-10-11T17:00:54Z") == expected)
        #expect(TrackerDate.parse("2014-10-11 17:00:54") == expected)
        #expect(TrackerDate.parse("yesterday") == nil)
        #expect(TrackerDate.parse(TrackerDate.string(from: expected)) == expected)
    }

    /// A tracker whose pull errors, exactly as SIMKL's activities-gated pull does when the network drops.
    private struct FailingPullTracker: WatchTracker {
        let id: TrackerID
        let flag = SyncFlag()
        func reachable() async -> Bool { true }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
        func pullWatchlist(since: Date?) async -> [WatchlistEntry] {
            flag.set()          // the fetch threw; we do NOT know that there was nothing
            return []
        }
        func consumePullFailure() async -> Bool { flag.consume() }
    }

    private struct HealthyTracker: WatchTracker {
        let id: TrackerID
        func reachable() async -> Bool { true }
        func scrobble(_ action: ScrobbleAction, item: TrackedItem, progress: Double) async {}
    }

    /// The watermark bug: reachability is probed BEFORE the pull, so a tracker that was up at probe time but
    /// failed mid-pull looked like it had answered. For SIMKL — which skips a fetch when `/activities` says
    /// the category is unchanged since the watermark — advancing past an unfetched change loses it forever.
    @Test("a tracker whose pull failed is reported, so its watermark can be held back")
    func test_pullFailure_isReportedPerTracker() async {
        let failing = FailingPullTracker(id: .simkl)
        let sync = WatchSync([failing, HealthyTracker(id: .other)])

        _ = await sync.pullWatchlist(since: Date(timeIntervalSince1970: 100))
        let failed = await sync.trackersWithPullFailures()
        #expect(failed == [.simkl], "only the tracker that errored")
    }

    @Test("the failure flag is one-shot — consuming it clears it")
    func test_pullFailure_isConsumedOnce() async {
        let failing = FailingPullTracker(id: .simkl)
        let sync = WatchSync([failing])

        _ = await sync.pullWatchlist(since: nil)
        #expect(await sync.trackersWithPullFailures() == [.simkl])
        // A later cycle that succeeds must not inherit the previous failure and stall the watermark forever.
        #expect(await sync.trackersWithPullFailures().isEmpty)
    }

    @Test("a clean pull reports no failures")
    func test_pullFailure_noneWhenHealthy() async {
        let sync = WatchSync([HealthyTracker(id: .other), HealthyTracker(id: .simkl)])
        _ = await sync.pullWatchlist(since: nil)
        #expect(await sync.trackersWithPullFailures().isEmpty)
    }
}
