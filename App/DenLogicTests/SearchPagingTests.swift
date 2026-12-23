import DenKit
import Foundation
import SwiftUI
import Testing
@testable import Den

/// Search's grid grows a page at a time. Each page used to re-map, re-filter, re-compare, re-hash and re-snapshot
/// every page before it; now it is added on its own. What the grid shows must be exactly what rebuilding it whole
/// gives.
@MainActor
@Suite("Search results paging")
struct SearchPagingTests {
    private static func media(_ id: Int) -> SearchItem {
        .media(MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)",
                         overview: "An overview long enough to make comparing and hashing it cost something.",
                         posterPath: "/t\(id).jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil))
    }

    private static func person(_ id: Int) -> SearchItem {
        .person(Person(id: TMDBID(id), name: "P\(id)", biography: "", profilePath: nil, knownForDepartment: nil,
                       birthday: nil, placeOfBirth: nil))
    }

    /// Pages of 20, a person now and then, and a repeat of an earlier title in some pages.
    private static func pages(_ count: Int) -> [[SearchItem]] {
        (0..<count).map { page in
            var items = (0..<20).map { media(page * 20 + $0) }
            if page % 3 == 1 { items.insert(person(page), at: 5) }
            if page > 0, page % 4 == 0 { items.append(media(page * 20 - 3)) }
            return items
        }
    }

    // MARK: The slice the view hands the grid

    @Test("slicing page by page gives what slicing the whole list gives, under the cap too")
    func sliceMatchesFullRebuild() {
        for cap in [2_000, 50] {
            let slice = SearchResultsSlice()
            var results: [SearchItem] = []
            for page in Self.pages(12) {
                results += page
                slice.update(results, generation: 1, cap: cap)
                let full = results.filter { if case .media = $0 { return true } else { return false } }
                #expect(slice.shown == Array(full.prefix(cap)))
                #expect(slice.resultCount == full.count)
            }
            // A new list starts over rather than appending to the old one.
            let fresh = Array(Self.pages(1)[0].reversed())
            slice.update(fresh, generation: 2, cap: cap)
            #expect(slice.shown == Array(fresh.filter { if case .media = $0 { true } else { false } }.prefix(cap)))
        }
    }

    @Test("people destination slices only people into a uniform grid")
    func peopleSliceExcludesTitles() {
        let results = Self.pages(5).flatMap { $0 }
        let slice = SearchResultsSlice()
        slice.update(results, generation: 1, cap: 2_000, destination: .people)
        let people = results.filter { if case .person = $0 { return true } else { return false } }
        #expect(slice.shown == people)
        #expect(slice.resultCount == people.count)
    }

    // MARK: The grid

    private typealias Grid = FocusMemoryRowController<SearchItem, EmptyView>

    private func grid() -> Grid {
        let grid = Grid(itemWidth: 200, itemHeight: 396, spacing: 40, sideInset: 40, axis: .vertical,
                        fillsHeight: false, topInset: 24, accessibilityID: { _ in "" }, onSelect: { _ in },
                        onReachEnd: nil, content: { _, _ in EmptyView() })
        grid.loadViewIfNeeded()
        return grid
    }

    private func update(_ grid: Grid, _ items: [SearchItem], generation: Int?) {
        grid.update(items: items, listGeneration: generation, accessibilityID: { _ in "" }, onSelect: { _ in },
                    onReachEnd: nil, content: { _, _ in EmptyView() })
    }

    @Test("a grid fed page by page shows what a grid given the whole list shows, repeats dropped")
    func gridAppendMatchesFullRebuild() {
        let appended = grid()
        var items: [SearchItem] = []
        for page in Self.pages(12) {
            items += page
            update(appended, items, generation: 7)
            let rebuilt = grid()
            update(rebuilt, items, generation: nil)
            #expect(appended.itemsShown == rebuilt.itemsShown)
            #expect(appended.itemsShown == items.uniqued())
        }
        // A new generation is a new list, even when it is longer.
        let other = Self.pages(13).flatMap { $0 }.reversed().map { $0 }
        update(appended, other, generation: 8)
        #expect(appended.itemsShown == other.uniqued())
    }

    /// A poster row keys its cards by title, so one title that arrives twice with different fields — a hydrated copy,
    /// a second source — is one card, whether it comes in a rebuilt list or an appended page.
    @Test("a row keyed by title shows a title once however its fields differ")
    func rowKeyedByTitleShowsEachTitleOnce() {
        func card(_ id: Int, _ title: String, poster: String?) -> MediaItem {
            MediaItem(identifier: MediaIdentifier(id, .movie), title: title, overview: "", posterPath: poster,
                      backdropPath: nil, voteAverage: 7, releaseDate: nil)
        }
        let row = FocusMemoryRowController<MediaItem, EmptyView>(
            itemWidth: 220, itemHeight: 426, spacing: 28, sideInset: 40, axis: .horizontal, fillsHeight: false,
            topInset: 24, accessibilityID: { _ in "" }, onSelect: { _ in }, onReachEnd: nil,
            content: { _, _ in EmptyView() })
        // As `PosterRow` makes its row (`identified(by: \.identifier)`).
        row.itemKey = { AnyHashable($0.identifier) }
        row.loadViewIfNeeded()
        func show(_ items: [MediaItem], generation: Int?) {
            row.update(items: items, listGeneration: generation, accessibilityID: { _ in "" }, onSelect: { _ in },
                       onReachEnd: nil, content: { _, _ in EmptyView() })
        }
        let first = [card(1, "Heat", poster: nil), card(2, "Ronin", poster: "/r.jpg"), card(1, "Heat", poster: "/h.jpg")]
        show(first, generation: nil)
        #expect(row.itemsShown.map(\.identifier) == [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)])
        #expect(row.itemsShown.first?.posterPath == nil, "the first copy is the one shown")

        show([card(3, "Thief", poster: nil)], generation: 5)
        show([card(3, "Thief", poster: nil), card(3, "Thief", poster: "/t.jpg"), card(4, "Collateral", poster: nil)],
             generation: 5)
        #expect(row.itemsShown.map(\.identifier) == [MediaIdentifier(3, .movie), MediaIdentifier(4, .movie)],
                "an appended page drops a title the row already shows")
    }

    @Test("BENCH appending page 100 to a 2,000-card grid: whole-list rebuild vs one page")
    func appendBenchmark() {
        let pages = Self.pages(101)
        let before = pages.dropLast().flatMap { $0 }
        let after = before + pages[100]
        func fastest(_ generation: Int?) -> Duration {
            (0..<7).map { _ in
                let grid = grid()
                update(grid, before, generation: generation)
                let start = ContinuousClock.now
                update(grid, after, generation: generation)
                return start.duration(to: .now)
            }.min() ?? .zero
        }
        let full = fastest(nil), incremental = fastest(1)
        func slice(_ generation: (Int, Int)) -> Duration {
            (0..<7).map { _ in
                let slice = SearchResultsSlice()
                slice.update(before, generation: generation.0, cap: 2_000)
                let start = ContinuousClock.now
                slice.update(after, generation: generation.1, cap: 2_000)
                return start.duration(to: .now)
            }.min() ?? .zero
        }
        let sliceFull = slice((1, 2)), sliceIncremental = slice((1, 1))
        print("BENCH search page 101 onto \(before.count) results: grid \(Self.ms(full)) ms rebuilt vs "
              + "\(Self.ms(incremental)) ms appended; slice \(Self.ms(sliceFull)) ms rebuilt vs "
              + "\(Self.ms(sliceIncremental)) ms appended")
    }

    // MARK: The model

    @Test("a genre's pages extend one list: the generation holds and the list equals every page mapped at once")
    func modelAppendsUnderOneGeneration() async {
        let model = SearchModel(discovery: MockDiscovery(), preferences: UserPreferences(
            defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!),
            library: LibraryModel(store: InMemoryLibraryStore()))
        await model.explore(Genre(id: 35, name: "Comedy"))
        let generation = model.resultsGeneration
        var pages: [[MediaItem]] = []
        for page in 1...5 {
            pages.append((try? await MockDiscovery().discover(genreID: 35, mediaType: .movie, page: page)) ?? [])
        }
        for _ in 0..<5 { await model.loadMoreGenre() }
        #expect(model.resultsGeneration == generation, "pages only extend the list")
        guard case .loaded(let shown) = model.state else {
            Issue.record("no results: \(model.state)")
            return
        }
        #expect(shown == pages.flatMap { $0 }.uniqued(by: \.identifier).map { .media($0) })

        await model.explore(Genre(id: 18, name: "Drama"))
        #expect(model.resultsGeneration != generation, "another genre is a new list")
    }

    @Test("an old first-page failure cannot replace a newer category or stop its paging")
    func staleInitialFailureDoesNotMutateNewBrowse() async {
        let discovery = ControlledGenreDiscovery()
        let model = pagingModel(discovery)
        let oldRequest = PageRequest(genre: 28, page: 1)
        let newRequest = PageRequest(genre: 35, page: 1)
        let oldLoad = Task { await model.explore(Genre(id: oldRequest.genre, name: "Action")) }
        await discovery.wait(for: oldRequest)

        let newLoad = Task { await model.explore(Genre(id: newRequest.genre, name: "Comedy")) }
        await discovery.wait(for: newRequest)
        let first = genrePage(newRequest)
        await discovery.succeed(newRequest, with: first)
        await newLoad.value

        await discovery.fail(oldRequest)
        await oldLoad.value
        #expect(model.activeGenre?.id == newRequest.genre)
        #expect(shownIDs(model) == first.map(\.identifier), "the stale error did not replace Comedy")

        let nextRequest = PageRequest(genre: newRequest.genre, page: 2)
        let nextLoad = Task { await model.loadMoreGenre() }
        await discovery.wait(for: nextRequest)
        let second = genrePage(nextRequest)
        await discovery.succeed(nextRequest, with: second)
        await nextLoad.value
        #expect(shownIDs(model) == (first + second).map(\.identifier),
                "Comedy still pages after Action's stale initial failure")
    }

    @Test("a title browse cannot publish after switching to People")
    func staleTitleBrowseDoesNotMutatePeople() async {
        let discovery = ControlledGenreDiscovery()
        let model = pagingModel(discovery)
        let request = PageRequest(genre: 28, page: 1)
        let titleLoad = Task { await model.explore(Genre(id: request.genre, name: "Action")) }
        await discovery.wait(for: request)

        model.setDestination(.people)
        await discovery.succeed(request, with: genrePage(request))
        await titleLoad.value

        #expect(model.destination == .people)
        if case .empty = model.state {} else {
            Issue.record("the replaced title browse published into People")
        }
    }

    @Test("an old later-page failure cannot exhaust a newer category")
    func stalePaginationFailureDoesNotExhaustNewBrowse() async {
        let discovery = ControlledGenreDiscovery()
        let model = pagingModel(discovery)
        let oldFirst = PageRequest(genre: 28, page: 1)
        let oldInitialLoad = Task { await model.explore(Genre(id: oldFirst.genre, name: "Action")) }
        await discovery.wait(for: oldFirst)
        await discovery.succeed(oldFirst, with: genrePage(oldFirst))
        await oldInitialLoad.value

        let oldNext = PageRequest(genre: oldFirst.genre, page: 2)
        let oldNextLoad = Task { await model.loadMoreGenre() }
        await discovery.wait(for: oldNext)

        let newFirst = PageRequest(genre: 18, page: 1)
        let newInitialLoad = Task { await model.explore(Genre(id: newFirst.genre, name: "Drama")) }
        await discovery.wait(for: newFirst)
        let first = genrePage(newFirst)
        await discovery.succeed(newFirst, with: first)
        await newInitialLoad.value
        await discovery.fail(oldNext)
        await oldNextLoad.value

        #expect(model.activeGenre?.id == newFirst.genre)
        #expect(shownIDs(model) == first.map(\.identifier))
        let newNext = PageRequest(genre: newFirst.genre, page: 2)
        let newNextLoad = Task { await model.loadMoreGenre() }
        await discovery.wait(for: newNext)
        let second = genrePage(newNext)
        await discovery.succeed(newNext, with: second)
        await newNextLoad.value
        #expect(shownIDs(model) == (first + second).map(\.identifier),
                "Drama still pages after Action's stale page-two failure")
    }

    @Test("a later-page failure retains results and Retry resumes the exact page")
    func paginationFailureIsRetryableWithoutSkippingOrDuplicating() async {
        let discovery = ControlledGenreDiscovery()
        let model = pagingModel(discovery)
        let firstRequest = PageRequest(genre: 35, page: 1)
        let initial = Task { await model.explore(Genre(id: firstRequest.genre, name: "Comedy")) }
        await discovery.wait(for: firstRequest)
        let first = genrePage(firstRequest)
        await discovery.succeed(firstRequest, with: first)
        await initial.value

        let failedRequest = PageRequest(genre: firstRequest.genre, page: 2)
        let failed = Task { await model.loadMoreGenre() }
        await discovery.wait(for: failedRequest)
        await discovery.fail(failedRequest)
        await failed.value

        #expect(model.pageFailure?.page == 2)
        #expect(model.pageFailure?.message == "Couldn’t reach TMDB. Check your connection.")
        #expect(shownIDs(model) == first.map(\.identifier), "the loaded page remains visible")

        // Reach-end is inert while a deliberate Retry is pending.
        await model.loadMoreGenre()
        #expect(model.pageFailure?.page == 2)

        let cancelledRetry = Task { await model.retryFailedPage() }
        await discovery.wait(for: failedRequest)
        cancelledRetry.cancel()
        await discovery.cancel(failedRequest)
        await cancelledRetry.value

        #expect(model.pageFailure?.page == 2, "a cancelled Retry must retain its visible failure")
        #expect(shownIDs(model) == first.map(\.identifier))

        let retry = Task { await model.retryFailedPage() }
        await discovery.wait(for: failedRequest)
        let second = genrePage(failedRequest)
        await discovery.succeed(failedRequest, with: second)
        await retry.value

        #expect(model.pageFailure == nil)
        #expect(shownIDs(model) == (first + second).map(\.identifier),
                "Retry appends page two once, without skipping it or replacing page one")
    }

    private func pagingModel(_ discovery: ControlledGenreDiscovery) -> SearchModel {
        SearchModel(
            discovery: discovery,
            preferences: UserPreferences(defaults: UserDefaults(suiteName: "den.test.\(UUID().uuidString)")!),
            library: LibraryModel(store: InMemoryLibraryStore())
        )
    }

    private func genrePage(_ request: PageRequest) -> [MediaItem] {
        (0..<3).map { offset in
            let id = request.genre * 1_000 + request.page * 10 + offset
            return MediaItem(identifier: MediaIdentifier(id, .movie), title: "G\(request.genre)-P\(request.page)-\(offset)",
                             overview: "", posterPath: "/\(id).jpg", backdropPath: nil,
                             voteAverage: 7, releaseDate: nil, genreIDs: [request.genre])
        }
    }

    private func shownIDs(_ model: SearchModel) -> [MediaIdentifier] {
        guard case .loaded(let items) = model.state else {
            Issue.record("expected loaded results, got \(model.state)")
            return []
        }
        return items.compactMap(\.mediaIdentifier)
    }

    private static func ms(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.2f", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
    }
}

private struct PageRequest: Hashable, Sendable {
    let genre: Int
    let page: Int
}

/// A provider that deliberately ignores task cancellation and releases requests in the test's chosen order.
/// Real HTTP providers can finish this way too; the model, rather than cooperative cancellation, owns stale fencing.
private actor ControlledGenreDiscovery: Discovery {
    private let base = MockDiscovery()
    private var pending: [PageRequest: CheckedContinuation<[MediaItem], Error>] = [:]
    private var arrivals: [PageRequest: [CheckedContinuation<Void, Never>]] = [:]

    func wait(for request: PageRequest) async {
        guard !pending.keys.contains(request) else { return }
        await withCheckedContinuation { arrivals[request, default: []].append($0) }
    }

    func succeed(_ request: PageRequest, with items: [MediaItem]) {
        guard let continuation = pending.removeValue(forKey: request) else {
            preconditionFailure("no pending request for \(request)")
        }
        continuation.resume(returning: items)
    }

    func fail(_ request: PageRequest) {
        guard let continuation = pending.removeValue(forKey: request) else {
            preconditionFailure("no pending request for \(request)")
        }
        continuation.resume(throwing: TMDBError.transport("controlled stale failure"))
    }

    func cancel(_ request: PageRequest) {
        guard let continuation = pending.removeValue(forKey: request) else {
            preconditionFailure("no pending request for \(request)")
        }
        continuation.resume(throwing: CancellationError())
    }

    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] {
        let request = PageRequest(genre: query.primaryGenre ?? query.genres.first ?? -1, page: page)
        return try await withCheckedThrowingContinuation { continuation in
            precondition(!pending.keys.contains(request), "duplicate request for \(request)")
            pending[request] = continuation
            arrivals.removeValue(forKey: request)?.forEach { $0.resume() }
        }
    }

    func homeRows() async throws -> [MediaRow] { try await base.homeRows() }
    func homeRecipeRows() async -> [MediaRow] { await base.homeRecipeRows() }
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        try await base.movies(catalog, page: page)
    }
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
        try await base.series(catalog, page: page)
    }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] {
        try await base.discover(genreID: genreID, mediaType: mediaType, page: page)
    }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] {
        try await base.recommendations(identifier, page: page)
    }
    func search(_ query: String) async throws -> [SearchItem] { try await base.search(query) }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await base.detail(id) }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        try await base.person(id)
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        try await base.episodes(seriesID: seriesID, season: season)
    }
}
