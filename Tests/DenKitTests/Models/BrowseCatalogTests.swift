import Foundation
import Testing
@testable import DenKit

/// The Movies and Series tabs' taste head and tail, which the TV and the phone both build from `BrowseCatalog`.
@Suite("Shared Browse catalog")
struct BrowseCatalogTests {
    /// A household library at real size: 1,800 titles across both types, most watchlisted, a third watched, some
    /// liked — thrillers (53) and crime (80) the strongest taste for films, drama (18) for series.
    static func household(_ count: Int = 1_800) -> [LibraryRecord] {
        let movieGenres = [[53, 80], [53], [80, 18], [28], [35], [27]]
        let tvGenres = [[18], [18, 80], [10765], [35]]
        return (1...count).map { n in
            let type: MediaType = n.isMultiple(of: 3) ? .tv : .movie
            let genres = type == .movie ? movieGenres[n % movieGenres.count] : tvGenres[n % tvGenres.count]
            let at = Date(timeIntervalSince1970: Double(1_700_000_000 + n * 60))
            return LibraryRecord(
                id: MediaIdentifier(n, type), status: n.isMultiple(of: 3) || n.isMultiple(of: 5) ? .watched : .watchlist,
                reaction: n.isMultiple(of: 7) ? .like : nil, addedAt: at, title: "Title \(n)", genreIDs: genres, at: at
            )
        }
    }

    @Test("a big library's taste leads: three 'Because you watch' rows, then a tail that repeats none of them")
    func tasteHeadAtRealSize() throws {
        let records = Self.household()
        let started = ContinuousClock.now
        let head = BrowseCatalog.genreRows(for: .movie, records: records, hiddenGenres: [])
        let tail = BrowseCatalog.tail(for: .movie, records: records, hiddenGenres: [], subgenres: ["Heist"],
                                      moods: ["Tense"], minYear: nil, currentYear: 2026)
        #expect(ContinuousClock.now - started < .milliseconds(250), "building the tab stays off the frame budget")

        #expect(head.count == 3)
        let first = try #require(head.first)
        #expect(["genre-53", "genre-80"].contains(first.id), "the library's strongest film genre leads")
        #expect(first.heading.id == ShelfHeading.becauseGenre("x").id)
        let headGenres = Set(head.compactMap { row -> Int? in
            guard case .discover(let query) = row.source else { return nil }
            return query.genres.first
        })
        #expect(tail.count > 30)
        #expect(!tail.contains { row in
            guard case .discover(let query) = row.source, query.genres.count == 1 else { return false }
            return headGenres.contains(query.genres[0])
        }, "a taste genre is not repeated as a tail row")
        #expect(tail.contains { $0.id == "subgenre-Heist-movie" })
    }

    @Test("a hidden genre is dropped from the head and the tail; the next taste genre does not replace it")
    func hiddenGenresDropped() {
        let records = Self.household()
        let top = BrowseCatalog.genreIDs(for: .movie, records: records, hiddenGenres: []).ids
        let hidden = top[0]
        let head = BrowseCatalog.genreRows(for: .movie, records: records, hiddenGenres: [hidden])
        #expect(head.map(\.id) == top.dropFirst().map { "genre-\($0)" })
        let tail = BrowseCatalog.tail(for: .movie, records: records, hiddenGenres: [hidden], subgenres: [],
                                      moods: [], minYear: nil, currentYear: 2026)
        #expect(!tail.contains { $0.id == "genre-\(hidden)-movie" })
    }

    @Test("no taste yet: the explore genres, named plainly, and the tail without them")
    func noTaste() {
        let head = BrowseCatalog.genreRows(for: .tv, records: [], hiddenGenres: [])
        let explore = GenreCatalog.exploreChips(.tv).prefix(3).map { "genre-\($0.id)" }
        #expect(head.map(\.id) == Array(explore))
        #expect(head.allSatisfy { $0.heading.id != ShelfHeading.becauseGenre("x").id })
        let tail = BrowseCatalog.tail(for: .tv, records: [], hiddenGenres: [], subgenres: [], moods: [],
                                      minYear: nil, currentYear: 2026, shownRowIDs: ["decade-2020-tv"])
        #expect(!tail.contains { $0.id == "decade-2020-tv" })
        #expect(!tail.contains { row in explore.contains { "\($0)-tv" == row.id } })
    }
}
