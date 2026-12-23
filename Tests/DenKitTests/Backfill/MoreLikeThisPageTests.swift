import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `MoreLikeThisPage` — the one More Like This rule for every client: atlas's neighbours, then TMDB's
/// recommendations from their first page; TMDB's `/similar` never.
@Suite("MoreLikeThisPage")
struct MoreLikeThisPageTests {
    private static func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id: TMDBID(id), mediaType: .movie), title: "\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil, genreIDs: [])
    }

    /// TMDB recommendations page `n` is one card with id `1000 + n`; the pages asked are recorded.
    private final class TMDB: Sendable {
        private let asked = Mutex<[Int]>([])
        var pages: [Int] { asked.withLock { $0 } }
        var recommendations: MoreLikeThisPage.Recommendations {
            { [self] page in
                asked.withLock { $0.append(page) }
                return [MoreLikeThisPageTests.item(1000 + page)]
            }
        }
    }

    /// atlas listing `ids`, sliced by skip/limit, with `total` = all of them.
    private static func atlas(_ ids: [Int]) -> MoreLikeThisPage.Neighbours {
        { skip, limit in
            (Array(ids.dropFirst(skip).prefix(limit)).map(item), ids.count)
        }
    }

    // Greetings from the North (TMDB 347106) is outside atlas's corpus: `/index/similar` answers `total: 0`.
    @Test("a title atlas has no neighbours for is TMDB's recommendations, from their first page")
    func test_unindexedTitleIsRecommendations() async {
        let tmdb = TMDB()
        let first = await MoreLikeThisPage.load(1, neighbours: Self.atlas([]), recommendations: tmdb.recommendations)
        let second = await MoreLikeThisPage.load(2, neighbours: Self.atlas([]), recommendations: tmdb.recommendations)
        #expect(first.map(\.identifier.id.rawValue) == [1001])
        #expect(second.map(\.identifier.id.rawValue) == [1002])
        #expect(tmdb.pages == [1, 2])
    }

    @Test("atlas leads for every page it lists; TMDB pads after it from page 1, with no gap")
    func test_atlasThenRecommendationsFromPageOne() async {
        let tmdb = TMDB()
        let atlas = Self.atlas(Array(1...30))   // two pages of 24
        var row: [Int] = []
        for page in 1...4 {
            row += await MoreLikeThisPage.load(page, neighbours: atlas, recommendations: tmdb.recommendations)
                .map(\.identifier.id.rawValue)
        }
        #expect(row == Array(1...30) + [1001, 1002])
        #expect(tmdb.pages == [1, 2])
    }

    @Test("no atlas is TMDB's recommendations page for page")
    func test_noAtlas() async {
        let tmdb = TMDB()
        _ = await MoreLikeThisPage.load(3, neighbours: nil, recommendations: tmdb.recommendations)
        #expect(tmdb.pages == [3])
    }

    @Test("an atlas that fails hands over to TMDB from its first page")
    func test_atlasFailure() async {
        struct Down: Error {}
        let tmdb = TMDB()
        let row = await MoreLikeThisPage.load(1, neighbours: { _, _ in throw Down() },
                                              recommendations: tmdb.recommendations)
        #expect(row.map(\.identifier.id.rawValue) == [1001])
    }

    @Test("the continuation starts after a policy-empty physical page and never repeats its allowed successor")
    func physicalContinuation() async {
        let asked = Mutex<[Int]>([])
        let neighbours: MoreLikeThisPage.Neighbours = { skip, _ in
            asked.withLock { $0.append(skip) }
            let ids = skip == 24 ? [2] : skip == 48 ? [3] : []
            return (ids.map(Self.item), 72)
        }
        let recommendations: MoreLikeThisPage.Recommendations = { _ in [] }

        let first = await MoreLikeThisPage.advance(
            neighbours: neighbours, recommendations: recommendations
        )
        let firstPage = first.page
        #expect(firstPage?.items.map(\.identifier.id.rawValue) == [2])
        #expect(firstPage?.next == .atlas(skip: 48))
        #expect(firstPage?.physicalRequests == 2)
        let second = await MoreLikeThisPage.advance(
            from: firstPage?.next ?? .initial, neighbours: neighbours, recommendations: recommendations
        )
        #expect(second.page?.items.map(\.identifier.id.rawValue) == [3])
        #expect(asked.withLock { $0 } == [0, 24, 48])
    }

    @Test("the fixed physical-page budget preserves the exact continuation without repeating a page")
    func consecutiveEmptyPages() async {
        let asked = Mutex<[Int]>([])
        let neighbours: MoreLikeThisPage.Neighbours = { skip, _ in
            asked.withLock { $0.append(skip) }
            return (skip == 72 ? [Self.item(4)] : [], 96)
        }
        let bounded = await MoreLikeThisPage.advance(
            requestBudget: 3, neighbours: neighbours, recommendations: { _ in [] }
        )
        #expect(bounded == .budgetExhausted(.atlas(skip: 72)))
        #expect(asked.withLock { $0 } == [0, 24, 48])

        let resumed = await MoreLikeThisPage.advance(
            from: .atlas(skip: 72), requestBudget: 3,
            neighbours: neighbours, recommendations: { _ in [] }
        )
        #expect(resumed.page?.items.map(\.identifier.id.rawValue) == [4])
        #expect(resumed.page?.next == .recommendations(page: 1))
        #expect(resumed.page?.physicalRequests == 1)
        #expect(asked.withLock { $0 } == [0, 24, 48, 72])
    }

    @Test("budget exhaustion keeps load-more; only an empty upstream recommendations page exhausts")
    func allEmptyExhaustion() async {
        let atlasAsked = Mutex<[Int]>([])
        let tmdbAsked = Mutex<[Int]>([])
        let neighbours: MoreLikeThisPage.Neighbours = { skip, _ in
            atlasAsked.withLock { $0.append(skip) }
            return ([], 72)
        }
        let recommendations: MoreLikeThisPage.Recommendations = { page in
            tmdbAsked.withLock { $0.append(page) }
            return []
        }
        let bounded = await MoreLikeThisPage.advance(
            requestBudget: 3, neighbours: neighbours, recommendations: recommendations
        )
        #expect(bounded == .budgetExhausted(.recommendations(page: 1)))
        #expect(atlasAsked.withLock { $0 } == [0, 24, 48])
        #expect(tmdbAsked.withLock { $0 }.isEmpty)

        let exhausted = await MoreLikeThisPage.advance(
            from: .recommendations(page: 1), requestBudget: 3,
            neighbours: neighbours, recommendations: recommendations
        )
        #expect(exhausted.page == MoreLikeThisPage.Page(items: [], next: nil))
        #expect(tmdbAsked.withLock { $0 } == [1])
    }

    @Test("a transient failure retries the failed physical page without rebuilding earlier empty pages")
    func transientFailureCursor() async {
        struct Down: Error {}
        let attempts = Mutex<[Int: Int]>([:])
        let neighbours: MoreLikeThisPage.Neighbours = { skip, _ in
            let attempt = attempts.withLock { values in
                values[skip, default: 0] += 1
                return values[skip, default: 0]
            }
            if skip == 24, attempt == 1 { throw Down() }
            return (skip == 24 ? [Self.item(2)] : [], 48)
        }
        let failed = await MoreLikeThisPage.advance(neighbours: neighbours, recommendations: { _ in [] })
        #expect(failed == .retry(.atlas(skip: 24)))
        let retried = await MoreLikeThisPage.advance(
            from: .atlas(skip: 24), neighbours: neighbours, recommendations: { _ in [] }
        )
        #expect(retried.page?.items.map(\.identifier.id.rawValue) == [2])
        #expect(attempts.withLock { $0 } == [0: 1, 24: 2])
    }
}
