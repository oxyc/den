import Foundation
import Testing
@testable import DenKit

@Suite("Genre catalog")
struct GenreCatalogTests {
    @Test("names resolve per media type")
    func test_names() {
        #expect(GenreCatalog.name(878, .movie) == "Science Fiction")
        #expect(GenreCatalog.name(10759, .tv) == "Action & Adventure")
        #expect(GenreCatalog.name(10759, .movie) == nil)   // tv-only id
        #expect(GenreCatalog.name(1, .person) == nil)
    }

    @Test("id(named:) reverses name(_:_:)")
    func test_idNamed() {
        #expect(GenreCatalog.id(named: "Science Fiction", .movie) == 878)
        #expect(GenreCatalog.id(named: "Crime", .movie) == 80)
        #expect(GenreCatalog.id(named: "Action & Adventure", .tv) == 10759)
        #expect(GenreCatalog.id(named: "Nope", .movie) == nil)
        #expect(GenreCatalog.id(named: "Crime", .person) == nil)
    }

    @Test("explore chips are non-empty + resolvable")
    func test_chips() {
        let movieChips = GenreCatalog.exploreChips(.movie)
        #expect(movieChips.count > 5)
        #expect(movieChips.allSatisfy { GenreCatalog.name($0.id, .movie) == $0.name })
        #expect(GenreCatalog.exploreChips(.person).isEmpty)
    }
}

@Suite("Language catalog")
struct LanguageCatalogTests {
    @Test("common languages resolve by code")
    func test_names() {
        #expect(LanguageCatalog.name("hi") == "Hindi")
        #expect(LanguageCatalog.name("ja") == "Japanese")
        #expect(LanguageCatalog.name("zz") == nil)
        #expect(LanguageCatalog.common.count > 10)
    }

    @Test("native rendition identifiers preserve BCP-47 detail and normalize known aliases")
    func renditionIdentifiers() {
        #expect(LanguageCatalog.renditionIdentifier("es-419") == "es-419")
        #expect(LanguageCatalog.renditionIdentifier("ZH-hant-tw") == "zh-Hant-TW")
        #expect(LanguageCatalog.renditionIdentifier("spa-419") == "es-419")
        #expect(LanguageCatalog.renditionIdentifier("pob_BR") == "pt-BR")
        #expect(LanguageCatalog.renditionIdentifier("English") == "en")
    }
}

@Suite("Library insights — top genres (M4-06)")
struct LibraryInsightsTests {
    private let t = Date(timeIntervalSince1970: 1000)
    private func record(_ id: Int, _ type: MediaType, genres: [Int],
                        reaction: Reaction? = nil, status: WatchStatus = .none) -> LibraryRecord {
        var r = LibraryRecord(id: MediaIdentifier(id, type), status: status, addedAt: t, genreIDs: genres, at: t)
        r.reaction = Stamped(reaction, at: t)
        return r
    }

    @Test("ranks genres by weighted reaction/status, filtered by media type")
    func test_topGenres() {
        let records = [
            record(1, .movie, genres: [18, 80], reaction: .love),    // Drama+Crime +3 each
            record(2, .movie, genres: [18], status: .watched),       // Drama +2
            record(3, .movie, genres: [27], reaction: .like),        // Horror +2
            record(4, .tv, genres: [18], reaction: .love),           // tv Drama — excluded for movie
        ]
        let top = LibraryInsights.topGenres(records, mediaType: .movie, limit: 3)
        // IDF rarity (DT-A) up-weights the specific genre: Crime 3×1.35=4.05 leads the broad Drama
        // (3+2)×0.5=2.5; Horror 2×1.2=2.4.
        #expect(top.first == 80)            // Crime leads (rarity-weighted — the Drama fix)
        #expect(top.contains(18))           // Drama present
        #expect(top.contains(27))           // Horror present
    }

    @Test("dislike subtracts; net-negative genres drop out")
    func test_dislike() {
        let records = [
            record(1, .movie, genres: [27], reaction: .dislike),     // Horror −2
            record(2, .movie, genres: [35], reaction: .like),        // Comedy +2
        ]
        let top = LibraryInsights.topGenres(records, mediaType: .movie)
        #expect(top == [35])                // only Comedy survives
    }

    @Test("no signal → empty")
    func test_empty() {
        #expect(LibraryInsights.topGenres([], mediaType: .movie).isEmpty)
    }

    // DT-E AC7 — the indexed primaryGenre overrides a title's TMDB genres; un-indexed titles fall back.
    @Test("indexed primaryGenre overrides TMDB genres, with fallback")
    func test_topGenres_indexedPrimaryOverride() {
        let records = [
            record(1, .movie, genres: [18, 80], status: .watched),   // Crime+Drama; indexed → Crime
            record(2, .movie, genres: [18], status: .watched),       // Drama; NOT indexed → fallback to its genres
        ]
        let top = LibraryInsights.topGenres(records, mediaType: .movie,
                                            primaryGenre: { $0 == 1 ? 80 : nil })
        #expect(top.first == 80)     // Crime leads via the index (not Drama)
        #expect(top.contains(18))    // Drama still present from the un-indexed fallback record
        // With no resolver, the un-indexed behavior is unchanged (Crime still wins by IDF, Drama present).
        let noIndex = LibraryInsights.topGenres(records, mediaType: .movie)
        #expect(noIndex.contains(80) && noIndex.contains(18))
    }
}
