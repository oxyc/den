import DenKit
import Foundation
import Observation
import Testing
@testable import DenLibraryClient

/// A screen about one title retains an exact-title cell while mounted, and a library write for any other title must
/// not redraw it or visit cells already retired with historical views.
@MainActor
@Suite("Library observation per title")
struct LibraryTitleObservationTests {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var value: Bool { lock.withLock { raised } }
        func set() { lock.withLock { raised = true } }
    }

    private func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "", posterPath: "/t\(id).jpg",
                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    /// Whether reading `read` registers an observation that `change` then fires.
    private func redraws(_ read: () -> Void, after change: () async -> Void) async -> Bool {
        let fired = Flag()
        withObservationTracking { read() } onChange: { fired.set() }
        await change()
        return fired.value
    }

    @Test("a write for another title fires nothing; one for this title does, with the record `record(_:)` gives")
    func perTitle() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let shown = item(1), other = item(2)
        let observer = LibraryTitleObserver()
        defer { observer.retire() }
        #expect(observer.record(for: shown.identifier, in: library) == nil)

        let unrelated = await redraws({ _ = observer.record(for: shown.identifier, in: library) }, after: {
            await library.toggleWatchlist(other)
        })
        #expect(!unrelated, "another title's watchlist write leaves this title's readers alone")
        #expect(library.isInWatchlist(other.identifier))

        let own = await redraws({ _ = observer.record(for: shown.identifier, in: library) }, after: {
            await library.toggleWatchlist(shown)
        })
        #expect(own)
        #expect(observer.record(for: shown.identifier, in: library) == library.record(shown.identifier))
        #expect(observer.record(for: shown.identifier, in: library)?.status.value == .watchlist)

        let removed = await redraws({ _ = observer.record(for: shown.identifier, in: library) }, after: {
            await library.toggleWatchlist(shown)
        })
        #expect(removed)
        #expect(observer.record(for: shown.identifier, in: library) == library.record(shown.identifier))
    }

    @Test("a title's first observed read never acquires the whole-library lookup")
    func firstPerTitleReadIsNarrow() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let shown = item(1), other = item(2)
        let observer = LibraryTitleObserver()
        defer { observer.retire() }

        let unrelated = await redraws({ _ = observer.record(for: shown.identifier, in: library) }, after: {
            await library.toggleWatchlist(other)
        })

        #expect(!unrelated, "seeding the title cell must not leave a one-time whole-library observation")
        #expect(library.isInWatchlist(other.identifier))
    }

    @Test("large browsing churn retires ownership and bounds the next publication scan to live cells")
    func largeChurnRetiresAndBoundsScans() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()

        for id in 0..<5_000 {
            let cell = library.observeTitle(item(id).identifier)
            cell.retire()
        }
        #expect(library.activeTitleCellCount == 0)

        let live = (5_000..<5_016).map { library.observeTitle(item($0).identifier) }
        #expect(library.activeTitleCellCount == live.count)
        await library.toggleWatchlist(item(5_008))
        #expect(library.lastTitleCellScanCount == live.count,
                "raw publication visits the mounted generation, not the 5,000 retired ids")
        #expect(live[8].record?.status.value == .watchlist)
        for cell in live { cell.retire() }
        #expect(library.activeTitleCellCount == 0)
    }

    @Test("large non-nil mounted-view churn retires every record and reacquires fresh state")
    func largeNonNilMountedViewChurn() async {
        let date = Date(timeIntervalSince1970: 1)
        let records = (0..<5_000).map { id in
            LibraryRecord(
                id: item(id).identifier, status: .watchlist, addedAt: date,
                title: "T\(id)", posterPath: "/t\(id).jpg", at: date
            )
        }
        let library = LibraryModel(store: InMemoryLibraryStore(records))
        await library.refresh()

        for id in records.indices {
            let observer = LibraryTitleObserver()
            #expect(observer.record(for: item(id).identifier, in: library) == records[id])
            #expect(observer.record(for: item(id).identifier, in: library) == records[id],
                    "a mounted view's repeated reads share one exact-title cell")
            observer.retire()
        }
        #expect(library.activeTitleCellCount == 0,
                "5,000 non-nil mounted generations must not become retained browsing history")

        let reappeared = LibraryTitleObserver()
        #expect(reappeared.record(for: item(2_500).identifier, in: library) == records[2_500])
        #expect(library.activeTitleCellCount == 1)
        reappeared.retire()
        #expect(library.activeTitleCellCount == 0)
    }

    @Test("a visible cell keeps identity; retirement blocks stale publication and reappearance is fresh")
    func identityRetirementAndReappearance() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let shown = item(7)
        let visible = library.observeTitle(shown.identifier)
        let identity = ObjectIdentifier(visible)

        await library.toggleWatchlist(shown)
        #expect(ObjectIdentifier(visible) == identity)
        #expect(visible.record?.status.value == .watchlist)

        visible.retire()
        await library.toggleWatchlist(shown)
        #expect(visible.record?.status.value == .watchlist,
                "a completion published after retirement cannot mutate the retired view state")
        #expect(library.activeTitleCellCount == 0)
        let removed = library.record(shown.identifier)
        #expect(removed?.status.value == WatchStatus.none,
                "removing Watchlist membership retains the active record's other library axes")

        let reappeared = library.observeTitle(shown.identifier)
        #expect(ObjectIdentifier(reappeared) != identity)
        #expect(reappeared.record == removed,
                "a new mounted generation seeds from current model authority, not the retired cell's snapshot")
        await library.toggleWatchlist(shown)
        #expect(reappeared.record?.status.value == .watchlist)
        reappeared.retire()
    }

    @Test("profile/library replacement never reuses the old model's cell")
    func libraryReplacement() async {
        let first = LibraryModel(store: InMemoryLibraryStore())
        let second = LibraryModel(store: InMemoryLibraryStore())
        await first.refresh()
        await second.refresh()
        let shown = item(9)
        let observer = LibraryTitleObserver()
        #expect(first.activeTitleCellCount == 0, "constructing speculative view state acquires no cell")
        #expect(observer.record(for: shown.identifier, in: first) == nil)
        let oldIdentity = observer.cellIdentity
        #expect(first.activeTitleCellCount == 1)
        #expect(observer.record(for: shown.identifier, in: first) == nil)
        #expect(observer.cellIdentity == oldIdentity, "a visible view keeps one stable cell")

        #expect(observer.record(for: shown.identifier, in: second) == nil)
        #expect(observer.cellIdentity != oldIdentity)
        #expect(first.activeTitleCellCount == 0)
        #expect(second.activeTitleCellCount == 1)
        await first.toggleWatchlist(shown)
        #expect(observer.record(for: shown.identifier, in: second) == nil,
                "the retired profile cannot publish into its replacement")
        await second.toggleWatchlist(shown)
        #expect(observer.record(for: shown.identifier, in: second)?.status.value == .watchlist)
        observer.retire()
    }

    @Test("retiring the last view releases the model's strong ownership")
    func memoryOwnership() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        weak var released: LibraryTitleCell?
        do {
            let cell = library.observeTitle(item(11).identifier)
            released = cell
            #expect(released != nil)
            cell.retire()
        }
        #expect(released == nil)
        #expect(library.activeTitleCellCount == 0)
    }

    @Test("observation invalidation may retire a cell during a bounded publication")
    func retirementDuringPublication() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let shown = item(12)
        let retiring = library.observeTitle(shown.identifier)
        let survivor = library.observeTitle(item(13).identifier)
        withObservationTracking { _ = retiring.record } onChange: {
            MainActor.assumeIsolated { retiring.retire() }
        }

        await library.toggleWatchlist(shown)

        #expect(library.lastTitleCellScanCount == 2)
        #expect(library.activeTitleCellCount == 1)
        #expect(retiring.record?.status.value == .watchlist)
        survivor.retire()
    }

    @Test("reading the whole library's lookup, by contrast, redraws for any title")
    func wholeLibraryLookupObservesEverything() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let fired = await redraws({ _ = library.isInWatchlist(item(1).identifier) }, after: {
            await library.toggleWatchlist(item(2))
        })
        #expect(fired, "why Detail retains an exact-title cell instead of reading `isInWatchlist`")
    }

    @Test("a Seen-only write publishes neither Watchlist nor Continue Watching again")
    func ownedCollectionsPublishOnlyWhenChanged() async {
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let saved = item(1)
        let continuing = item(2)
        await library.toggleWatchlist(saved)
        #expect(await library.updateProgress(continuing.identifier, to: 0.4))

        let before = library.contentRevision
        let watchlistRedrew = await redraws({ _ = library.watchlist }, after: {
            await library.toggleWatched(self.item(3))
        })
        #expect(!watchlistRedrew)
        #expect(library.contentRevision > before, "the complete-library revision still reports the Seen write")

        let continueRedrew = await redraws({ _ = library.continueWatching }, after: {
            await library.toggleWatched(self.item(4))
        })
        #expect(!continueRedrew)

        let relevant = await redraws({ _ = library.watchlist }, after: {
            await library.toggleWatchlist(saved)
        })
        #expect(relevant, "a real Watchlist membership change must still publish its owned collection")

        let relevantProgress = await redraws({ _ = library.continueWatching }, after: {
            #expect(await library.updateProgress(continuing.identifier, to: 0.5))
        })
        #expect(relevantProgress, "a real Continue Watching progress change must still publish its collection")

        let relevantSeen = await redraws({ _ = library.watched }, after: {
            await library.toggleWatched(self.item(5))
        })
        #expect(relevantSeen, "a real Seen membership change must still publish its collection")
    }
}
