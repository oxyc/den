import DenKit
import Foundation
import Testing
@testable import Den

/// The detail page's title lists go on for as long as there is anything to show (CLAUDE.md: "paginate, don't cap"),
/// and "More Like This" is the index's neighbours first, with TMDB only padding the end.
@MainActor
@Suite("Detail lists are endless")
struct DetailEndlessListsTests {
    nonisolated private static func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                  posterPath: "/p.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    /// TMDB's recommendations are ids 9001…, the index's titles 1…120, and the person has `films` credits.
    private struct StubDiscovery: Discovery {
        var films = 0
        var related: [MediaItem] = []
        func mediaItem(for id: MediaIdentifier) async -> MediaItem? { DetailEndlessListsTests.item(id.id.rawValue) }
        func homeRows() async throws -> [MediaRow] { [] }
        func homeRecipeRows() async -> [MediaRow] { [] }
        func movies(_ c: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func series(_ c: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { .init(items: [], page: 1, totalPages: 1) }
        func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
        func discover(_ q: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
        func recommendations(_ i: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
        func search(_ q: String) async throws -> [SearchItem] { [] }
        func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
            let bundle = try await MockDiscovery().detail(id)
            return DetailBundle(detail: bundle.detail, credits: bundle.credits, related: related,
                                imdb: bundle.imdb, trailerKey: bundle.trailerKey)
        }
        func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
            let (person, _) = try await MockDiscovery().person(id)
            let credits = (0..<films).map { FilmographyEntry(item: DetailEndlessListsTests.item(5_000 + $0), role: "Self", department: "Acting") }
            return (person, credits)
        }
        func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
    }

    /// atlas answering with far more neighbours than a shelf, or with nothing at all — the two states the
    /// row has to tell apart, since one is "keep paging" and the other is "TMDB's list is the row".
    private func neighbours(_ answering: Bool) -> @Sendable (MediaIdentifier, Int) async -> [MediaIdentifier] {
        { seed, depth in
            // Only 1...120 are in the corpus, so a seed outside it gets nothing — which is the state
            // `titleOutsideTheIndexFallsBackToTMDB` and `gatedPageIsNotTheEnd` are about. A stub that
            // answered for every seed would quietly turn both of those into a different test.
            guard answering, (1...120).contains(seed.id.rawValue) else { return [] }
            return (1...120).filter { $0 != seed.id.rawValue }.prefix(depth).map { MediaIdentifier($0, seed.mediaType) }
        }
    }

    private let tmdbRecs = (9_001...9_006).map { DetailEndlessListsTests.item($0) }
    private func isTMDB(_ item: MediaItem) -> Bool { item.identifier.id.rawValue >= 9_000 }

    /// A loaded detail model. `indexed` false is atlas answering nothing for this title.
    private func loadedModel(titleID: Int = 1, indexed: Bool = true, films: Int = 0,
                             related: [MediaItem] = []) async throws -> DetailModel {
        let model = DetailModel(id: MediaIdentifier(titleID, .movie),
                                discovery: StubDiscovery(films: films, related: related),
                                serverNeighbours: neighbours(indexed))
        await model.load()
        return model
    }

    /// Pages until the list ends; the page numbers TMDB is asked for are recorded.
    private func drain(_ model: DetailModel, tmdbPages: [Int: [MediaItem]],
                       asked: Box = Box()) async throws -> [[MediaItem]] {
        let rawPage: (Int) async throws -> [MediaItem] = { page in
            asked.pages.append(page)
            return tmdbPages[page] ?? []
        }
        var pages: [[MediaItem]] = []
        while pages.count < 60 {
            let next = try await model.nextMoreLikeThis(rawPage: rawPage, admit: { $0 })
            if next.isEmpty { break }
            pages.append(next)
        }
        return pages
    }
    private final class Box { var pages: [Int] = [] }

    @Test("a person's row holds their whole filmography, not the first forty")
    func personRowIsNotCapped() async throws {
        let model = try await loadedModel(films: 120)
        let row = try #require(model.relatedRows.first { $0.id.hasPrefix("actor-") || $0.id.hasPrefix("director-") })
        #expect(row.items.count == 120, "forty was the old slice; the person has 120 credits")
    }

    @Test("with index neighbours the row is the index alone: TMDB's recommendations are not in it")
    func indexLeadsAndTMDBIsAbsentFromTheFirstShelf() async throws {
        let model = try await loadedModel(related: tmdbRecs)
        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        #expect(!row.items.isEmpty)
        #expect(row.items.allSatisfy { !isTMDB($0) }, "a TMDB title leads the row: \(row.items.map(\.title))")
        #expect(row.items.count <= DetailModel.neighbourDepth)
    }

    @Test("the index runs on through every neighbour before TMDB pads the end, and nothing repeats")
    func tmdbOnlyPadsAfterTheIndexIsExhausted() async throws {
        let model = try await loadedModel(related: tmdbRecs)
        var shown = try #require(model.relatedRows.first { $0.id == "more-like-this" }).items
        let asked = Box()
        let more = try await drain(model, tmdbPages: [1: tmdbRecs, 2: [Self.item(9_101), Self.item(9_102)]], asked: asked)
        shown += more.flatMap { $0 }

        #expect(Set(shown.map(\.identifier)).count == shown.count, "a title was shown twice")
        let firstTMDB = try #require(shown.firstIndex(where: isTMDB), "TMDB never padded the row")
        #expect(shown[..<firstTMDB].allSatisfy { !isTMDB($0) })
        #expect(shown[firstTMDB...].allSatisfy(isTMDB), "an index title came after a TMDB one: not led by the index")
        #expect(Set(shown[..<firstTMDB].map(\.identifier)) == Set((2...120).map { MediaIdentifier($0, .movie) }),
                "TMDB started before the index had given all 119 neighbours")
        // 6 from page 1 (the bundle's list) and 2 from page 2, and TMDB is only asked for what the bundle lacks.
        #expect(shown[firstTMDB...].count == 8)
        #expect(asked.pages.first == 2, "page 1 is the bundle's own list and is not fetched again")
    }

    @Test("a title the index has no neighbours for gets TMDB's list, paged from its second page")
    func titleOutsideTheIndexFallsBackToTMDB() async throws {
        let model = try await loadedModel(titleID: 500, related: tmdbRecs)
        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        #expect(row.items.map(\.identifier) == tmdbRecs.map(\.identifier), "the row is TMDB's list, as before")

        let asked = Box()
        let more = try await drain(model, tmdbPages: [2: [Self.item(9_101)], 3: [Self.item(9_102)]], asked: asked)
        #expect(more.flatMap { $0 }.map(\.identifier.id.rawValue) == [9_101, 9_102])
        #expect(asked.pages.first == 2, "the pager carries on from TMDB's second page")
    }

    @Test("with no index loaded the row is TMDB's list at once, and pages on from TMDB")
    func noIndexFallsBackToTMDB() async throws {
        let model = try await loadedModel(indexed: false, related: tmdbRecs)
        let row = try #require(model.relatedRows.first { $0.id == "more-like-this" })
        #expect(row.items.map(\.identifier) == tmdbRecs.map(\.identifier))
        let more = try await drain(model, tmdbPages: [2: [Self.item(9_101)]])
        #expect(more.flatMap { $0 }.map(\.identifier.id.rawValue) == [9_101])
    }

    @Test("a TMDB page the visibility gate empties is skipped, not taken for the end of the list")
    func gatedPageIsNotTheEnd() async throws {
        let model = try await loadedModel(titleID: 500, related: tmdbRecs)
        let hidden = [Self.item(9_101)], shown = [Self.item(9_102), Self.item(9_103)]
        let rawPage: (Int) async throws -> [MediaItem] = { page in
            let pages = [2: hidden, 3: shown]
            return pages[page] ?? []
        }
        let got = try await model.nextMoreLikeThis(rawPage: rawPage,
                                                   admit: { $0.filter { $0.identifier.id.rawValue != 9_101 } })
        #expect(got.map(\.identifier.id.rawValue) == [9_102, 9_103],
                "page 2 was emptied by the gate, but page 3 was still asked for")
    }

    @Test("a failed TMDB continuation retries the same page and keeps the row alive")
    func tmdbFailureDoesNotBecomeEndOfList() async throws {
        let model = try await loadedModel(titleID: 500, related: tmdbRecs)
        let attempts = Box()
        var shouldFail = true
        let rawPage: (Int) async throws -> [MediaItem] = { page in
            attempts.pages.append(page)
            if shouldFail {
                shouldFail = false
                throw TMDBError.transport("controlled recommendations failure")
            }
            return [Self.item(9_101), Self.item(9_102)]
        }

        do {
            _ = try await model.nextMoreLikeThis(rawPage: rawPage, admit: { $0 })
            Issue.record("the first continuation unexpectedly succeeded")
        } catch {
            #expect(attempts.pages == [2])
        }

        let recovered = try await model.nextMoreLikeThis(rawPage: rawPage, admit: { $0 })
        #expect(attempts.pages == [2, 2], "Retry must not skip the failed TMDB page")
        #expect(recovered.map(\.identifier.id.rawValue) == [9_101, 9_102])
    }
}
