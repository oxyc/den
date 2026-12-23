import DenKit
import Foundation
import Testing
@testable import Den

/// Stands in for atlas's pooled `-coming` charts. `titles` is read when a load starts, as the real source
/// reads the service picks; `holdNext` parks the next load until `release()`, to make it finish late.
@MainActor
private final class ComingFeed {
    var titles: [PooledTitle] = []
    var holdNext = false
    private(set) var held: CheckedContinuation<Void, Never>?

    func load() async -> [PooledTitle] {
        let answer = titles
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
        }
        return answer
    }

    func release() {
        held?.resume()
        held = nil
    }
}

@MainActor
@Suite("Home Coming Soon")
struct HomeComingSoonTests {
    private func title(_ id: Int, _ services: [String] = ["Netflix"]) -> PooledTitle {
        PooledTitle(item: MediaItem(identifier: MediaIdentifier(id, .movie), title: "Coming \(id)", overview: "",
                                    posterPath: "/c\(id).jpg", backdropPath: nil, voteAverage: 0,
                                    releaseDate: nil),
                    services: services)
    }

    private func model(_ feed: ComingFeed) -> HomeModel {
        let preferences = UserPreferences(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!)
        return HomeModel(discovery: MockDiscovery(), preferences: preferences,
                         episodeProgress: EpisodeProgressStore(
                             defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!),
                         serviceComing: { await feed.load() })
    }

    private func rows(_ model: HomeModel) -> [MediaRow] {
        guard case .loaded(let rows) = model.state else { return [] }
        return rows
    }

    private func coming(_ model: HomeModel) -> [Int]? {
        rows(model).first { $0.id == HomeReleases.comingSoonRowID }?.items.map(\.tmdbID.rawValue)
    }

    @Test("one pooled row sits straight after New Releases and names each title's services")
    func test_rowPlacedAfterNewReleases() async {
        let feed = ComingFeed()
        feed.titles = [title(7, ["Netflix", "Max"]), title(8)]
        let home = model(feed)
        await home.load()

        let ids = rows(home).map(\.id)
        let newReleases = ids.firstIndex(of: "new-releases")
        #expect(newReleases.map { ids[$0 + 1] } == HomeReleases.comingSoonRowID)
        #expect(coming(home) == [7, 8])
        #expect(home.comingServices[MediaIdentifier(7, .movie)] == ["Netflix", "Max"])
    }

    /// No picks, no addon covering them, or atlas unreachable all arrive as an empty pool. The row must not
    /// exist at all then — neither an empty header nor a skeleton that never resolves.
    @Test("an empty pool shows no row, and a pool that empties takes the row away")
    func test_emptyPoolHidesRow() async {
        let feed = ComingFeed()
        let home = model(feed)
        await home.load()
        #expect(coming(home) == nil)

        feed.titles = [title(1)]
        await home.refreshComingSoon()
        #expect(coming(home) == [1])

        feed.titles = []
        await home.refreshComingSoon()
        #expect(coming(home) == nil)
        #expect(!rows(home).isEmpty, "the rest of Home is untouched")
    }

    @Test("changing the picked services replaces the row with the new pool")
    func test_serviceChangeRefreshes() async {
        let feed = ComingFeed()
        feed.titles = [title(1), title(2)]
        let home = model(feed)
        await home.load()

        feed.titles = [title(3, ["Max"])]
        await home.refreshComingSoon()
        #expect(coming(home) == [3])
        #expect(home.comingServices[MediaIdentifier(3, .movie)] == ["Max"])
        #expect(home.comingServices[MediaIdentifier(1, .movie)] == nil)
    }

    /// Picks changed twice in quick succession: the load for the first change is slow and finishes after the
    /// load for the second. Its answer is for services no longer picked and must be thrown away.
    @Test("a load overtaken by a newer one is ignored when it finishes late")
    func test_staleLoadIgnored() async {
        let feed = ComingFeed()
        feed.titles = [title(1)]
        let home = model(feed)
        await home.load()

        feed.titles = [title(2)]
        feed.holdNext = true
        let slow = Task { await home.refreshComingSoon() }
        while feed.held == nil { await Task.yield() }

        feed.titles = [title(3)]
        await home.refreshComingSoon()
        #expect(coming(home) == [3])

        feed.release()
        await slow.value
        #expect(coming(home) == [3], "the stale answer did not overwrite the current one")
    }
}

@Suite("Coming Soon caption")
struct ComingSoonCaptionTests {
    @Test("only the Coming Soon row gets captions")
    func test_captionOnlyForComingSoon() {
        let other = MediaRow(id: "new-releases", title: "New Releases", items: [])
        #expect(HomeArrivals.caption(for: other, services: [:]) == nil)
        let row = MediaRow(id: HomeReleases.comingSoonRowID, title: "Coming Soon", items: [])
        #expect(HomeArrivals.caption(for: row, services: [:]) != nil)
    }
}
