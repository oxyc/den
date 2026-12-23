@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing

/// Regression guards for Home's row order and the router's retained scroll and tab state.
@Suite("Mobile retention regressions")
@MainActor
struct MobileRetentionRegressionTests {
    @Test("the Continue Watching rail keeps its order and identities while series shapes load")
    func continueRailOrderStableWhileSeriesShapesLoad() {
        let series = record(1, .tv, "Series")
        let movie = record(2, .movie, "Movie")
        let other = record(3, .tv, "Other series")
        let kept = SavedContinueWatching(records: [series, movie, other], subtitles: [series.id: "S2 · E3"])

        // The saved row holds the slot before the episode projection, so the rail is never `.loading` here.
        let slot = MobileHomeContinueSlot.resolve(hasEpisodeStore: true, fresh: nil, kept: kept, titleRecords: [movie])
        #expect(slot == .records(kept))

        let loading = MobileRailCell.cells(records: kept.records, showsProgress: true, captions: kept.subtitles,
                                           sizes: [:])
        let shaped = MobileRailCell.cells(
            records: kept.records, showsProgress: true, captions: kept.subtitles,
            sizes: [series.id: .seasons(3), other.id: .episodes(8)]
        )
        #expect(shaped.map(\.id) == loading.map(\.id), "series sizes arriving must not reorder the rail")
        #expect(shaped.map(\.index) == loading.map(\.index))
        #expect(shaped.map(\.caption) == loading.map(\.caption))
        #expect(shaped.map(\.seriesSize) == [.seasons(3), nil, .episodes(8)])
    }

    @Test("scroll points and retained tabs survive switching tabs and back")
    func scrollAndTabStateRetainedAcrossTabSwitches() {
        let router = MobileRouter()
        let home = CGPoint(x: 0, y: 1_240.5)
        let rail = CGPoint(x: 512, y: 0)
        let movies = CGPoint(x: 0, y: 880)
        router.rememberSettledScrollOffset(home, for: "home:owner:vertical")
        router.rememberSettledScrollOffset(rail, for: "home:owner:rail:continue")
        router.compactSelection = .movies
        router.rememberSettledScrollOffset(movies, for: "browse:owner:movies:vertical")
        router.compactSelection = .library
        router.compactSelection = .settings
        router.compactSelection = .home

        #expect(router.retains(.movies) && router.retains(.library) && router.retains(.settings))
        #expect(router.settledScrollOffset(for: "home:owner:vertical") == home)
        #expect(router.settledScrollOffset(for: "home:owner:rail:continue") == rail)
        #expect(router.settledScrollOffset(for: "browse:owner:movies:vertical") == movies)
    }

    @Test("rewriting an unchanged scroll point or position notifies no observer")
    func unchangedScrollWritesAreNoOps() {
        let router = MobileRouter()
        let key = "home:owner:vertical"
        let offset = CGPoint(x: 0, y: 300)
        let position = ScrollPosition(edge: .top)
        router.rememberSettledScrollOffset(offset, for: key)
        router.saveScrollPosition(position, for: key)

        let notified = Mutex(0)
        withObservationTracking {
            _ = router.settledScrollOffset(for: key)
            _ = router.savedScrollPosition(for: key)
        } onChange: { notified.withLock { $0 += 1 } }
        router.rememberSettledScrollOffset(offset, for: key)
        router.saveScrollPosition(position, for: key)
        #expect(notified.withLock { $0 } == 0, "an unchanged write must not redraw every surface reading the router")

        router.rememberSettledScrollOffset(CGPoint(x: 0, y: 301), for: key)
        #expect(notified.withLock { $0 } == 1, "a real change still notifies")
        #expect(router.settledScrollOffset(for: key) == CGPoint(x: 0, y: 301))
    }

    private func record(_ id: Int, _ type: MediaType, _ title: String) -> LibraryRecord {
        LibraryRecord(
            id: MediaIdentifier(id, type), status: .watchlist,
            addedAt: Date(timeIntervalSince1970: Double(id)), title: title, at: Date()
        )
    }
}
