import Foundation
import Testing
@testable import DenKit

/// DT-K — the endless discovery feed generator. Deterministic, deep, unique ids, taste-ordered, decade rows
/// anchored to the passed-in year, and interleaved for variety.
@Suite("Discovery catalog (DT-K)")
struct DiscoveryCatalogTests {
    @Test("deep feed: many rows, unique ids, both media types, decades anchored to the year")
    func test_shape() {
        let movie = DiscoveryCatalog.categories(for: .movie, currentYear: 2026)
        #expect(movie.count > 40)                                        // far more than fits on screen
        #expect(Set(movie.map(\.id)).count == movie.count)              // ids unique
        #expect(movie.allSatisfy { $0.mediaType == .movie })

        // Decade rows: newest is the 2020s (from currentYear 2026), oldest the 1950s.
        let decades = movie.filter { $0.id.hasPrefix("decade-") }.map(\.title)
        #expect(decades.first == "2020s Movies" && decades.last == "1950s Movies")

        // A country row is titled by demonym + type word.
        #expect(movie.contains { $0.id == "country-KR-movie" && $0.title == "Korean Movies" })

        // TV feed differs (Series wording, tv genres).
        let tv = DiscoveryCatalog.categories(for: .tv, currentYear: 2026)
        #expect(tv.contains { $0.title == "Korean Series" })
        #expect(tv.allSatisfy { $0.mediaType == .tv })
    }

    @Test("preferred genres float to the front of the genre stream")
    func test_tasteOrder() {
        // Horror (27) isn't first in the default movie explore order; as a preferred genre it should lead.
        let cats = DiscoveryCatalog.categories(for: .movie, currentYear: 2026, preferredGenreIDs: [27])
        let genreIDs = cats.filter { $0.id.hasPrefix("genre-") }.map(\.id)
        #expect(genreIDs.first == "genre-27-movie")
    }

    @Test("index labels flow through as subgenre/mood sources")
    func test_indexLabels() {
        let cats = DiscoveryCatalog.categories(for: .movie, currentYear: 2026,
                                               subgenreLabels: ["Neo-Noir"], moodLabels: ["Slow-burn"])
        #expect(cats.contains { $0.source == .subgenre("Neo-Noir") && $0.title == "Neo-Noir" })
        #expect(cats.contains { $0.source == .mood("Slow-burn") })
    }

    @Test("the unhappy-ending plot-facet row is in both feeds, and not in a service's")
    func test_plotFacetRow() {
        for type in [MediaType.movie, .tv] {
            let cats = DiscoveryCatalog.categories(for: type, currentYear: 2026)
            let rows = cats.filter { if case .plotFacet = $0.source { return true } else { return false } }
            #expect(rows.map(\.title) == ["Not a happy ending"])
            #expect(rows.first?.source == .plotFacet(axis: "ending", value: "unhappy"))
        }
        // Service rows are TMDB-scoped to a provider; an atlas row cannot be.
        let service = DiscoveryCatalog.serviceCategories(serviceID: 8, mediaTypes: [.movie, .tv], currentYear: 2026)
        #expect(!service.contains { if case .plotFacet = $0.source { return true } else { return false } })
    }

    /// The specific rows must be reachable. They used to be appended AFTER the whole interleaved block —
    /// ~19 genres x 39 recipes x 10 decades x the country list — so a viewer met a hundred rows of
    /// "Horror Movies" before anything that said something, and the taxonomy might as well not have existed.
    @Test("granular index rows lead the feed instead of trailing the generic ones")
    func test_indexRowsLead() throws {
        let cats = DiscoveryCatalog.categories(
            for: .movie, currentYear: 2026,
            subgenreLabels: ["Slasher", "Neo-Noir"], moodLabels: ["Mind-bending"])
        #expect(cats.first?.source == .subgenre("Slasher"), "a tag row opens the feed")
        // Every tag row lands in the first handful of rounds, not past the generic tail.
        let lastIndexRow = cats.lastIndex { if case .discover = $0.source { return false } else { return true } }
        #expect(try #require(lastIndexRow) < 20,
                "3 tag rows interleaved across 5 streams must all appear early, not after ~80 generic rows")
        // Interleaving, not clustering: a generic row still follows the first tag row.
        if case .discover = cats[1].source {} else { Issue.record("expected a discover row second") }
    }

    @Test("min-year floor: drops fully-old decade rows + sets a release-date floor on discover queries")
    func test_minYear() {
        let cats = DiscoveryCatalog.categories(for: .movie, currentYear: 2026, minYear: 2000)
        #expect(!cats.contains { $0.id == "decade-1990-movie" || $0.id == "decade-1980-movie" })  // wholly old → gone
        #expect(cats.contains { $0.id == "decade-2000-movie" })                                    // the floor decade stays
        if case .discover(let q)? = cats.first(where: { $0.id == "genre-28-movie" })?.source {
            #expect(q.primaryGenre == 28)
            #expect(q.releaseDateGte == "2000-01-01")                                              // floor on genre rows
        } else { Issue.record("expected an Action genre row") }
        // No floor ⇒ the old decades are present and no release-date floor is set.
        let all = DiscoveryCatalog.categories(for: .movie, currentYear: 2026)
        #expect(all.contains { $0.id == "decade-1950-movie" })
    }

    @Test("interleave alternates across streams instead of clustering")
    func test_interleave() {
        func cat(_ n: String) -> DiscoveryCategory {
            DiscoveryCategory(id: n, title: n, mediaType: .movie, source: .subgenre(n))
        }
        let merged = DiscoveryCatalog.interleave([[cat("a1"), cat("a2")], [cat("b1")], [cat("c1"), cat("c2")]])
        #expect(merged.map(\.id) == ["a1", "b1", "c1", "a2", "c2"])
    }

    @Test("Home tail is shared, mixed, taste ordered, and drops curated duplicates")
    func test_homeCategories() {
        let rows = DiscoveryCatalog.homeCategories(
            currentYear: 2026,
            preferredGenreIDs: [.movie: [27], .tv: [9648]],
            subgenreLabels: ["Neo-Noir"], moodLabels: ["Slow-burn"],
            curatedRowIDs: ["top-series", "recipe-nordic-noir"]
        )
        #expect(rows.count > 80)
        #expect(rows[0].mediaType == .movie && rows[1].mediaType == .tv)
        #expect(rows.first { $0.id.hasPrefix("genre-") && $0.mediaType == .movie }?.id == "genre-27-movie")
        #expect(rows.first { $0.id.hasPrefix("genre-") && $0.mediaType == .tv }?.id == "genre-9648-tv")
        #expect(!rows.contains { $0.id == "acclaimed-tv" })
        #expect(!rows.contains { $0.id == "recipe-nordic-noir-movie" || $0.id == "recipe-nordic-noir-tv" })
    }

    @Test("Home's lead genres are the top three per media type; no index labels ranks by the record's ids")
    func test_homeGenres() {
        let t = Date(timeIntervalSince1970: 1000)
        func film(_ id: Int, _ type: MediaType, _ genres: [Int]) -> LibraryRecord {
            LibraryRecord(id: MediaIdentifier(id, type), status: .watched, addedAt: t, genreIDs: genres, at: t)
        }
        let records = [film(1, .movie, [80]), film(2, .movie, [27]), film(3, .movie, [35]),
                       film(4, .movie, [878]), film(5, .tv, [9648])]
        let genres = LibraryInsights.homeGenres(records)
        #expect(genres[.movie]?.count == 3)
        #expect(genres[.movie] == LibraryInsights.topGenres(records, mediaType: .movie, limit: 3))
        #expect(genres[.tv] == [9648])
    }
}
