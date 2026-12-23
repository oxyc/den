import Foundation
import Testing
@testable import DenKit

/// Ordering an arrivals chart (den-atlas's `denAt`). The restraint matters as much as the sort: a chart with no
/// dates must come back exactly as atlas sent it, because for every chart but `-coming` the order IS the answer.
@Suite("Arrival order")
struct ArrivalOrderTests {
    private func item(_ id: Int, arrivesAt: Date? = nil) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .tv), title: "Title \(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
                  arrivesAt: arrivesAt)
    }

    private func day(_ n: Double) -> Date { Date(timeIntervalSince1970: n * 86_400) }

    @Test("the soonest arrival leads")
    func test_arrivals_soonestLeads() {
        let ordered = [item(1, arrivesAt: day(30)), item(2, arrivesAt: day(2)), item(3, arrivesAt: day(9))]
            .soonestArrivalsFirst()
        #expect(ordered.map(\.tmdbID.rawValue) == [2, 3, 1])
    }

    /// atlas fills `denAt` only where it knows the day, so an undated title on an arrivals chart is still
    /// coming — it goes last rather than being dropped or leading.
    @Test("undated titles sort last, in the order atlas sent them")
    func test_arrivals_undatedLast() {
        let ordered = [item(1), item(2, arrivesAt: day(5)), item(3), item(4, arrivesAt: day(1))]
            .soonestArrivalsFirst()
        #expect(ordered.map(\.tmdbID.rawValue) == [4, 2, 1, 3])
    }

    /// The case that protects every other chart: nothing carries a date, so nothing is reordered. A chart from
    /// an atlas older than 0.41.0 — or a cached body from one — looks exactly like this.
    @Test("a chart with no dates is returned untouched")
    func test_arrivals_noDatesUnchanged() {
        let popular = [item(7), item(3), item(9)]
        #expect(popular.soonestArrivalsFirst().map(\.tmdbID.rawValue) == [7, 3, 9])
    }

    /// Two titles landing the same day keep the order they arrived in, so a row does not reshuffle itself
    /// between renders.
    @Test("ties keep their original order")
    func test_arrivals_stableOnTies() {
        let ordered = [item(5, arrivesAt: day(4)), item(6, arrivesAt: day(4)), item(7, arrivesAt: day(3))]
            .soonestArrivalsFirst()
        #expect(ordered.map(\.tmdbID.rawValue) == [7, 5, 6])
    }

    @Test("an empty row is empty, not a crash")
    func test_arrivals_empty() {
        #expect([MediaItem]().soonestArrivalsFirst().isEmpty)
    }

    /// Several services' charts pooled into one row. Turn-taking is the point: concatenating would make the row
    /// "everything on the first service, then the rest", which is a ranking nobody chose.
    @Test("charts take turns, so no one service owns the head of the row")
    func test_pooled_roundRobin() {
        let netflix = [item(1), item(2), item(3)]
        let max = [item(4), item(5)]
        #expect(MediaItem.pooled(charts: [netflix, max]).map(\.tmdbID.rawValue) == [1, 4, 2, 5, 3])
    }

    @Test("a title on two services appears once, at its earliest turn")
    func test_pooled_dedupes() {
        #expect(MediaItem.pooled(charts: [[item(1), item(2)], [item(2), item(3)]])
            .map(\.tmdbID.rawValue) == [1, 2, 3])
    }

    /// Dates win over the turn-taking, but only where atlas gave them — the undated keep the interleave.
    @Test("arrival dates reorder the pool, undated titles keep their turn order")
    func test_pooled_datesLead() {
        let first = [item(1, arrivesAt: day(9)), item(2)]
        let second = [item(3, arrivesAt: day(2)), item(4)]
        #expect(MediaItem.pooled(charts: [first, second]).map(\.tmdbID.rawValue) == [3, 1, 2, 4])
    }

    @Test("no charts, and empty charts, pool to nothing")
    func test_pooled_empty() {
        #expect(MediaItem.pooled(charts: []).isEmpty)
        #expect(MediaItem.pooled(charts: [[], []]).isEmpty)
    }

    /// One large service must not own the head of the row: a 3-title chart and a 1-title chart alternate
    /// until the short one runs out.
    @Test("pooled titles take turns and name the service each came from")
    func test_pooledTitles_fairAndNamed() {
        let pooled = MediaItem.pooledTitles(charts: [
            PooledChart(service: "Netflix", items: [item(1), item(2), item(3)]),
            PooledChart(service: "Max", items: [item(4)]),
        ])
        #expect(pooled.map(\.item.tmdbID.rawValue) == [1, 4, 2, 3])
        #expect(pooled.map(\.services) == [["Netflix"], ["Max"], ["Netflix"], ["Netflix"]])
    }

    /// Title 2 is Max's first pick and Netflix's second, so Max's turn names it first; a third chart for a
    /// service already named (the same service in a second media type) adds nothing.
    @Test("a title on two services is one card naming both, in the order their turns reached it")
    func test_pooledTitles_dedupeKeepsBothServices() {
        let pooled = MediaItem.pooledTitles(charts: [
            PooledChart(service: "Netflix", items: [item(1), item(2)]),
            PooledChart(service: "Max", items: [item(2), item(3)]),
            PooledChart(service: "Netflix", items: [item(2)]),
        ])
        #expect(pooled.map(\.item.tmdbID.rawValue) == [1, 2, 3])
        #expect(pooled[1].services == ["Max", "Netflix"])
    }

    /// The id is typed: TMDB numbers films and series separately, so film 5 and series 5 are two titles.
    @Test("a film and a series sharing a TMDB number stay two titles")
    func test_pooledTitles_typedIdentity() {
        let film = MediaItem(identifier: MediaIdentifier(5, .movie), title: "Film", overview: "",
                             posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
        let pooled = MediaItem.pooledTitles(charts: [
            PooledChart(service: "Netflix", items: [film]),
            PooledChart(service: "Max", items: [item(5)]),
        ])
        #expect(pooled.map(\.item.identifier) == [MediaIdentifier(5, .movie), MediaIdentifier(5, .tv)])
    }

    @Test("a duplicate's arrival date is kept: a date fills a gap, and the earlier date wins")
    func test_pooledTitles_dedupeKeepsDate() {
        let lent = MediaItem.pooledTitles(charts: [
            PooledChart(service: "Netflix", items: [item(1), item(2, arrivesAt: day(9))]),
            PooledChart(service: "Max", items: [item(3, arrivesAt: day(4)), item(1, arrivesAt: day(6))]),
        ])
        #expect(lent.map(\.item.tmdbID.rawValue) == [3, 1, 2])
        #expect(lent[1].item.arrivesAt == day(6))

        let earlier = MediaItem.pooledTitles(charts: [
            PooledChart(service: "Netflix", items: [item(1, arrivesAt: day(8))]),
            PooledChart(service: "Max", items: [item(1, arrivesAt: day(3))]),
        ])
        #expect(earlier.first?.item.arrivesAt == day(3))
    }

    @Test("dated titles lead soonest-first; undated ones follow in turn order and are not dropped")
    func test_pooledTitles_undatedLast() {
        let pooled = MediaItem.pooledTitles(charts: [
            PooledChart(service: "Netflix", items: [item(1), item(2, arrivesAt: day(9))]),
            PooledChart(service: "Max", items: [item(3), item(4, arrivesAt: day(2))]),
        ])
        #expect(pooled.map(\.item.tmdbID.rawValue) == [4, 2, 1, 3])
    }

    @Test("what landed on a service leads, what was released follows")
    func test_newReleases_arrivalsLead() {
        let merged = MediaItem.newReleases(arrivals: [item(1), item(2)], releases: [item(3), item(4)])
        #expect(merged.map(\.tmdbID.rawValue) == [1, 2, 3, 4])
    }

    /// The same film in both halves is one card, kept where the arrivals put it — otherwise a title that just
    /// landed AND just came out appears twice in one row.
    @Test("a title in both halves is named once, by the arrivals")
    func test_newReleases_dedupes() {
        let merged = MediaItem.newReleases(arrivals: [item(1), item(2)], releases: [item(2), item(3)])
        #expect(merged.map(\.tmdbID.rawValue) == [1, 2, 3])
    }

    /// Releases are not a fallback: with no services picked, or atlas unreachable, the row is exactly the
    /// release list it has always been.
    @Test("with no arrivals the row is the releases, unchanged")
    func test_newReleases_withoutArrivals() {
        #expect(MediaItem.newReleases(arrivals: [], releases: [item(3), item(4)])
            .map(\.tmdbID.rawValue) == [3, 4])
    }
}
