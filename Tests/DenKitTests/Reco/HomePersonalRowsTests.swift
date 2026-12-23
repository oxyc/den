import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Home's library-seeded rows, which the TV and the phone both build from `HomePersonalRows`.
@Suite("Shared Home personal rows")
struct HomePersonalRowsTests {
    private let base = URL(string: "https://atlas.example")!
    private let t = Date(timeIntervalSince1970: 1_700_000_000)

    /// A household library at real size: 1,500 titles, mostly watchlisted, every fourth watched, every ninth
    /// disliked. The newest titles were added last, so "most recently added" and "most recently watched" differ.
    private func household(_ count: Int = 1_500) -> [LibraryRecord] {
        (1...count).map { n in
            let at = t.addingTimeInterval(Double(n) * 60)
            var record = LibraryRecord(
                id: MediaIdentifier(n, n.isMultiple(of: 5) ? .tv : .movie),
                status: n.isMultiple(of: 4) ? .watched : .watchlist,
                reaction: n.isMultiple(of: 9) ? .dislike : nil, addedAt: at, title: "Title \(n)", at: at
            )
            if n.isMultiple(of: 4) { record.watchedAt = at }
            return record
        }
    }

    private func card(_ id: Int) -> String {
        #"{"type":"movie","id":\#(id),"title":"S\#(id)","posterPath":"/\#(id).jpg"}"#
    }

    private func suggest(_ ids: [Int]) -> MockHTTPClient.Stub {
        .json(#"{"titles":[\#(ids.map(card).joined(separator: ","))],"mixed":[],"total":\#(ids.count)}"#)
    }

    @Test("a big library's seeds: the two latest watched or liked, then the two latest watchlisted")
    func seedsAtRealSize() {
        let sorted = HomePersonalRows.byRecency(household())
        let seeds = HomePersonalRows.seeds(sorted)
        #expect(seeds.map(\.id.id.rawValue) == [1500, 1496, 1499, 1498])
        #expect(seeds.map(\.reason) == [.watched, .watched, .watchlisted, .watchlisted])
        let disliked = household().filter { $0.reaction.value == .dislike && $0.status.value == .watchlist }
        #expect(!seeds.contains { seed in seed.reason == .watched && disliked.contains { $0.id == seed.id } },
                "a watchlisted, disliked title never heads Because you watched")
    }

    @Test("rows come from atlas, without the library or an earlier row's titles, under Den Web's ids")
    func atlasRows() async {
        let library = household()
        let owned = Set(library.map(\.id))
        let mock = MockHTTPClient()
            .on("/index/suggest/movie/1496.json", suggest([1, 9001, 9002]))
            .on("/index/suggest/movie/1499.json", suggest([9002, 9003]))
            .on("/index/suggest/movie/1498.json", suggest([2, 3]))
            .on("/index/suggest/series/1500.json", suggest([9000]))
        let seeds = HomePersonalRows.seeds(HomePersonalRows.byRecency(library))
        let rows = await HomePersonalRows.seedRows(seeds, library: owned, atlas: AtlasIndex(httpClient: mock, baseURL: base),
                                                   fallback: RecoPipeline([FailIfCalled()]))
        #expect(rows.map(\.id) == ["byw-tv-1500", "byw-movie-1496", "wl-movie-1499"])
        #expect(rows.map { $0.items.map(\.tmdbID.rawValue) } == [[9000], [9001, 9002], [9003]])
        #expect(rows.first?.heading == .becauseWatched("Title 1500"))
        #expect(rows.last?.heading == .becauseWatchlisted("Title 1499"))
    }

    @Test("TMDB recommendations stand in only when atlas is unreachable")
    func fallbackOnlyWhenUnreachable() async {
        let seed = HomePersonalRows.Seed(id: MediaIdentifier(1, .movie), title: "Seed", reason: .watched)
        let reco = RecoPipeline([Canned(items: [MediaItem(identifier: MediaIdentifier(70, .movie), title: "R",
                                                          overview: "", posterPath: nil, backdropPath: nil,
                                                          voteAverage: 0, releaseDate: nil)])])
        let down = AtlasIndex(httpClient: MockHTTPClient().on("/index/suggest", .status(503)), baseURL: base)
        let fallen = await HomePersonalRows.seedRows([seed], library: [], atlas: down, fallback: reco)
        #expect(fallen.first?.items.map(\.tmdbID.rawValue) == [70])

        let empty = AtlasIndex(httpClient: MockHTTPClient().on("/index/suggest", suggest([])), baseURL: base)
        let none = await HomePersonalRows.seedRows([seed], library: [], atlas: empty,
                                                   fallback: RecoPipeline([FailIfCalled()]))
        #expect(none.isEmpty, "an empty atlas answer is an answer")

        let absent = await HomePersonalRows.seedRows([seed], library: [], atlas: nil, fallback: reco)
        #expect(absent.first?.id == "byw-movie-1")
    }

    @Test("no atlas at all: a big library still gets TMDB-based seed rows and You Might Also Like")
    func noAtlasMeansTMDBRows() async {
        let library = household()
        let owned = Set(library.map(\.id))
        let recommended = (8000..<8030).map {
            MediaItem(identifier: MediaIdentifier($0, .movie), title: "R\($0)", overview: "", posterPath: nil,
                      backdropPath: nil, voteAverage: 0, releaseDate: nil)
        }
        let reco = RecoPipeline([Canned(items: recommended)])
        let seeds = HomePersonalRows.seeds(HomePersonalRows.byRecency(library))
        let rows = await HomePersonalRows.seedRows(seeds, library: owned, atlas: nil, fallback: reco)
        #expect(rows.map(\.id) == ["byw-tv-1500"], "later seeds' identical TMDB answers dedupe away")
        #expect(rows.first?.items.count == 30)
        let picks = await HomePersonalRows.youMightAlsoLike(
            library: library.map(\.id), atlas: nil,
            hydrate: { _ in Issue.record("no atlas ids to hydrate"); return [] }, fallback: reco)
        #expect(picks.count == HomePersonalRows.rowLimit)
        #expect(picks.first?.tmdbID.rawValue == 8000)
    }

    @Test("You Might Also Like pools atlas over a big library and names at most a row")
    func youMightAlsoLike() async {
        let library = household().map(\.id)
        let pooled = (9000..<9060).map { #"{"type":"movie","id":\#($0)}"# }.joined(separator: ",")
        let mock = MockHTTPClient().on("/index/suggest.json",
                                       .json(#"{"perSeed":[],"pooled":[],"pooledMixed":[\#(pooled)]}"#))
        let asked = Mutex(0)
        let picks = await HomePersonalRows.youMightAlsoLike(
            library: library, atlas: AtlasIndex(httpClient: mock, baseURL: base),
            hydrate: { ids in
                asked.withLock { $0 = ids.count }
                return ids.map { MediaItem(identifier: $0, title: "", overview: "", posterPath: nil,
                                           backdropPath: nil, voteAverage: 0, releaseDate: nil) }
            }, fallback: RecoPipeline([FailIfCalled()]))
        #expect(picks.count == HomePersonalRows.rowLimit)
        #expect(asked.withLock { $0 } == HomePersonalRows.rowLimit, "only one row's titles are hydrated")
        #expect(picks.first?.tmdbID.rawValue == 9000)
    }
}

private struct FailIfCalled: RecoProvider {
    var tier: RecoTier { .tmdb }
    func isAvailable() async -> Bool { true }
    func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>,
                         limit: Int) async throws -> [MediaItem] {
        Issue.record("the fallback must not answer while atlas does")
        return []
    }
}

private struct Canned: RecoProvider {
    let items: [MediaItem]
    var tier: RecoTier { .tmdb }
    func isAvailable() async -> Bool { true }
    func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>,
                         limit: Int) async throws -> [MediaItem] { items }
}
