import DenKit
import DenLibraryClient
import Foundation
import Observation
import Testing
@testable import Den

/// The production projection and the same revision gate Watchlist mounts: remote episode writes must update the
/// retained shelf without making hidden or player-covered work rebuild it, and old profile authority must not land.
@MainActor
@Suite("Watchlist live Continue Watching")
struct WatchlistContinueLiveTests {
    @Observable
    @MainActor
    final class Player { var shown = false }

    @MainActor
    private final class MountedShelf {
        let gate = LibraryRevisionGate()
        let player = Player()
        let projection: WatchedProjection
        var shelf = WatchlistContinueShelf()
        private(set) var publications = 0

        init(_ projection: WatchedProjection) {
            self.projection = projection
            gate.follow(revision: { projection.continueRevision }, playerShown: { [weak self] in self?.player.shown == true },
                        refilter: { [weak self] in self?.adopt() })
            appear()
        }

        var items: [ContinueItem] { shelf.visibleItems(in: projection) }

        func appear() {
            gate.appeared()
            adopt()
        }

        func disappear() { gate.disappeared() }

        private func adopt() {
            var next = shelf
            guard next.adopt(projection.lastContinueItems(), from: projection, current: projection) else { return }
            shelf = next
            publications += 1
        }
    }

    private static let first = MediaIdentifier(501, .tv)
    private static let second = MediaIdentifier(502, .tv)
    private static func date(_ offset: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(offset)) }

    private static func item(_ id: MediaIdentifier) -> MediaItem {
        MediaItem(identifier: id, title: "Series \(id.id.rawValue)", overview: "", posterPath: "/p.jpg",
                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    private static func projection() async throws -> (EpisodeProgressStore, WatchedProjection) {
        let store = EpisodeProgressStore(
            defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")),
            now: { date(10_000) }
        )
        for id in [first, second] {
            store.noteShape(MediaDetail(
                identifier: id, title: item(id).title, overview: "", tagline: nil, posterPath: "/p.jpg",
                backdropPath: nil, voteAverage: 7, releaseDate: nil, genres: [], runtime: nil, status: nil,
                homepage: nil,
                seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "", overview: "", posterPath: nil,
                                 episodeCount: 2, airDate: nil)],
                lastEpisodeToAir: EpisodeCoord(season: 1, episode: 2)))
        }
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let projection = WatchedProjection(episodes: store, library: library)
        _ = await projection.continueItems()
        return (store, projection)
    }

    private static func settle(_ projection: WatchedProjection) async {
        _ = await projection.continueItems()
        // `LibraryRevisionGate` receives Observation's callback on the next main-actor job.
        await Task.yield()
        await Task.yield()
    }

    private static func episode(_ item: ContinueItem?) -> EpisodeProgressStore.Entry? {
        guard let item else { return nil }
        guard case .episode(let entry) = item else { return nil }
        return entry
    }

    @Test("a mounted shelf follows first progress, resume, order, next episode and dismissal without losing focus")
    func followsRemoteProgress() async throws {
        let (store, projection) = try await Self.projection()
        let mounted = MountedShelf(projection)

        store.record(series: Self.first, season: 1, episode: 1, fraction: 0.2,
                     seriesItem: Self.item(Self.first), timeSeconds: 240, at: Self.date(100), syncsSoon: false)
        await Self.settle(projection)
        var entry = try #require(Self.episode(mounted.items.first))
        #expect(entry.id == Self.first && entry.coord == EpisodeCoord(season: 1, episode: 1))
        #expect(entry.fraction == 0.2 && entry.resumeSeconds == 240)

        let focusedOrder = mounted.items.map(\.id)
        store.record(series: Self.first, season: 1, episode: 1, fraction: 0.65,
                     seriesItem: Self.item(Self.first), timeSeconds: 780, at: Self.date(200), syncsSoon: false)
        await Self.settle(projection)
        entry = try #require(Self.episode(mounted.items.first))
        #expect(entry.fraction == 0.65 && entry.resumeSeconds == 780)
        #expect(mounted.items.map(\.id) == focusedOrder)
        #expect(!FocusMemoryContentChange.isFresh(
            previousItems: focusedOrder, items: mounted.items.map(\.id),
            previousIdentity: "continue-watching", identity: "continue-watching"
        ), "a resume-only update keeps the focused card")

        store.record(series: Self.second, season: 1, episode: 1, fraction: 0.4,
                     seriesItem: Self.item(Self.second), timeSeconds: 480, at: Self.date(300), syncsSoon: false)
        await Self.settle(projection)
        #expect(mounted.items.map(\.id) == [Self.second, Self.first], "newest activity leads")
        #expect(!FocusMemoryContentChange.isFresh(
            previousItems: focusedOrder, items: mounted.items.map(\.id),
            previousIdentity: "continue-watching", identity: "continue-watching"
        ), "live reordering preserves shelf focus memory")

        store.record(series: Self.first, season: 1, episode: 1, fraction: 1,
                     seriesItem: Self.item(Self.first), timeSeconds: 1_200, at: Self.date(400), syncsSoon: false)
        await Self.settle(projection)
        entry = try #require(Self.episode(mounted.items.first { $0.id == Self.first }))
        #expect(entry.coord == EpisodeCoord(season: 1, episode: 2) && entry.fraction == 0,
                "completion advances to the next aired episode")

        store.dismiss(Self.first)
        await Self.settle(projection)
        #expect(mounted.items.map(\.id) == [Self.second])
    }

    @Test("hidden and player-covered progress coalesces to one current row")
    func boundsCoveredWork() async throws {
        let (store, projection) = try await Self.projection()
        let mounted = MountedShelf(projection)
        let baseline = mounted.publications
        mounted.disappear()
        for step in 1...4 {
            store.record(series: Self.first, season: 1, episode: 1, fraction: Double(step) / 10,
                         seriesItem: Self.item(Self.first), timeSeconds: Double(step * 120),
                         at: Self.date(step), syncsSoon: false)
            await Self.settle(projection)
        }
        #expect(mounted.publications == baseline, "a hidden mounted tab does no shelf publication")
        mounted.appear()
        #expect(mounted.publications == baseline + 1, "appearance adopts only the latest row")

        mounted.player.shown = true
        let covered = mounted.publications
        for step in 5...8 {
            store.record(series: Self.first, season: 1, episode: 1, fraction: Double(step) / 10,
                         seriesItem: Self.item(Self.first), timeSeconds: Double(step * 120),
                         at: Self.date(step), syncsSoon: false)
            await Self.settle(projection)
        }
        #expect(mounted.publications == covered, "progress under the player does no shelf publication")
        mounted.player.shown = false
        await Task.yield()
        #expect(mounted.publications == covered + 1, "closing the player adopts the latest row once")
        #expect(Self.episode(mounted.items.first)?.fraction == 0.8)
    }

    @Test("a replacement profile never draws or accepts the previous projection's row")
    func replacesAuthority() async throws {
        let (oldStore, oldProjection) = try await Self.projection()
        oldStore.record(series: Self.first, season: 1, episode: 1, fraction: 0.3,
                        seriesItem: Self.item(Self.first), timeSeconds: 360,
                        at: Self.date(100), syncsSoon: false)
        _ = await oldProjection.continueItems()
        var shelf = WatchlistContinueShelf()
        let adoptedOld = shelf.adopt(oldProjection.lastContinueItems(), from: oldProjection,
                                     current: oldProjection)
        #expect(adoptedOld)
        #expect(shelf.visibleItems(in: oldProjection).map(\.id) == [Self.first])

        let (currentStore, currentProjection) = try await Self.projection()
        #expect(shelf.visibleItems(in: currentProjection).isEmpty,
                "the copied row is authority-scoped before the replacement has projected")
        let acceptedLateOld = shelf.adopt(oldProjection.lastContinueItems(), from: oldProjection,
                                          current: currentProjection)
        #expect(!acceptedLateOld,
                "a late old-profile answer is refused")

        currentStore.record(series: Self.second, season: 1, episode: 1, fraction: 0.6,
                            seriesItem: Self.item(Self.second), timeSeconds: 720,
                            at: Self.date(200), syncsSoon: false)
        _ = await currentProjection.continueItems()
        let adoptedCurrent = shelf.adopt(currentProjection.lastContinueItems(), from: currentProjection,
                                         current: currentProjection)
        #expect(adoptedCurrent)
        #expect(shelf.visibleItems(in: currentProjection).map(\.id) == [Self.second])
    }
}
