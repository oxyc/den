import Foundation
import Testing
@testable import DenKit

@Suite("Shared Home discovery catalog")
struct HomeDiscoveryCatalogTests {
    private enum TestFailure: Error { case trending, releases, series, upcoming }

    private func item(_ id: Int, type: MediaType = .movie) -> MediaItem {
        MediaItem(
            identifier: MediaIdentifier(id, type),
            title: "Title \(id)",
            overview: "",
            posterPath: nil,
            backdropPath: nil,
            voteAverage: 0,
            releaseDate: nil
        )
    }

    private func page(_ items: [MediaItem]) -> Page<MediaItem> {
        Page(items: items, page: 1, totalPages: 1)
    }

    @Test("four shelves keep the canonical ids, titles, and order")
    func shelfShape() async throws {
        let catalog = HomeDiscoveryCatalog(
            trending: { type, window in
                #expect(type == .movie)
                #expect(window == .week)
                return page([item(1)])
            },
            discover: { _ in page([item(2)]) },
            series: { requested in
                #expect(requested == .topRated)
                return page([item(3, type: .tv)])
            },
            movies: { requested in
                #expect(requested == .upcoming)
                return page([item(4)])
            }
        )

        let shelves = try await catalog.shelves()
        #expect(shelves.map(\.id) == ["trending", "new-releases", "top-series", "upcoming"])
        #expect(shelves.map(\.title) == ["Trending This Week", "New Releases", "Top Rated Series", "Upcoming"])
        #expect(shelves.map(\.heading.id) == [
            "shelf.trending_week", "shelf.new_releases", "shelf.top_rated_series", "shelf.upcoming",
        ])
        #expect(shelves.map { $0.items.first?.tmdbID.rawValue } == [1, 2, 3, 4])
    }

    @Test("new releases use an exact 120-day window and scope only to subscription providers")
    func newReleaseQuery() throws {
        let now = try #require(TMDBDate.parse("2026-10-26"))
        let scoped = HomeDiscoveryCatalog.newReleasesQuery(
            mediaType: .tv,
            now: now,
            providerIDs: [8, 1899]
        )
        #expect(scoped.mediaType == .tv)
        #expect(scoped.releaseDateGte == "2026-06-28")
        #expect(scoped.releaseDateLte == "2026-10-26")
        #expect(scoped.voteCountGte == 50)
        #expect(scoped.watchProviders == [8, 1899])
        #expect(scoped.monetization == [DiscoverQuery.Monetization.flatrate])
        #expect(scoped.sortBy == "first_air_date.desc")
        #expect(scoped.parameters()["sort_by"] == "first_air_date.desc")

        let global = HomeDiscoveryCatalog.newReleasesQuery(now: now)
        #expect(global.watchProviders.isEmpty)
        #expect(global.monetization.isEmpty)
        #expect(global.sortBy == "primary_release_date.desc")

        let upcoming = HomeDiscoveryCatalog.upcomingSeriesQuery(now: now)
        #expect(upcoming.mediaType == .tv)
        #expect(upcoming.releaseDateGte == "2026-10-26")
        #expect(upcoming.releaseDateLte == nil)
        #expect(upcoming.watchProviders.isEmpty)
        #expect(upcoming.sortBy == "popularity.desc")
    }

    @Test("series browse leads with Popular and makes five series-specific requests")
    func seriesBrowseShape() async throws {
        let queries = QueryRecorder()
        let catalog = HomeDiscoveryCatalog(
            providerIDs: [8, 1796],
            now: try #require(TMDBDate.parse("2026-10-26")),
            trending: { type, _ in
                #expect(type == .tv)
                return self.page([self.item(1, type: .tv)])
            },
            discover: { query in
                await queries.record(query)
                return self.page([self.item(query.releaseDateLte == nil ? 4 : 2, type: .tv)])
            },
            series: { requested in
                self.page([self.item(requested == .popular ? 5 : 3, type: .tv)])
            },
            movies: { _ in
                Issue.record("series browse must not fetch a movie catalog")
                return self.page([])
            }
        )

        let shelves = try await catalog.shelves(for: .tv)
        #expect(shelves.map(\.id) == ["popular", "trending", "new-releases", "top-rated", "upcoming"])
        #expect(shelves.map(\.title) == [
            "Popular on TMDb", "Trending Series This Week", "New Releases", "Top Rated Series", "Coming Soon",
        ])
        #expect(shelves.map(\.heading.id) == [
            "atlas.catalog.popular_on", "shelf.trending_series_week", "shelf.new_releases",
            "shelf.top_rated_series", "shelf.coming_soon",
        ])
        #expect(shelves.map { $0.items.first?.tmdbID.rawValue } == [5, 1, 2, 3, 4])
        let recorded = await queries.values
        #expect(recorded.map(\.mediaType) == [.tv, .tv])
        #expect(recorded.contains { $0.watchProviders == [8, 1796] }, "New Releases keeps the service scope")
        #expect(recorded.contains { $0.watchProviders.isEmpty && $0.releaseDateLte == nil }, "Coming Soon is global")
    }

    @Test("the TV's Browse rows and the phone's shelves come from one list")
    func browseSpecsAreTheShelves() {
        for type in [MediaType.movie, .tv] {
            let specs = HomeDiscoveryCatalog.browseSpecs(for: type)
            #expect(specs.map(\.id) == ["popular", "trending", "new-releases", "top-rated", "upcoming"])
        }
        #expect(HomeDiscoveryCatalog.browseSpecs(for: .movie).first?.request == .movies(.popular))
        #expect(HomeDiscoveryCatalog.browseSpecs(for: .movie).last?.request == .movies(.upcoming))
    }

    @Test("the catalog passes provider scope into only the new-release request")
    func providerScopeAtFetch() async throws {
        let queries = QueryRecorder()
        let catalog = HomeDiscoveryCatalog(
            providerIDs: [8, 337],
            now: try #require(TMDBDate.parse("2026-10-26")),
            trending: { _, _ in self.page([self.item(1)]) },
            discover: {
                await queries.record($0)
                return self.page([self.item(2)])
            },
            series: { _ in self.page([self.item(3, type: .tv)]) },
            movies: { _ in self.page([self.item(4)]) }
        )

        _ = try await catalog.shelves()
        let recorded = await queries.values
        #expect(recorded.count == 1)
        #expect(recorded.first?.watchProviders == [8, 337])
        #expect(recorded.first?.monetization == [DiscoverQuery.Monetization.flatrate])
    }

    @Test("failed and empty endpoints drop independently while successful shelves retain canonical order")
    func partialFailure() async throws {
        let catalog = HomeDiscoveryCatalog(
            trending: { _, _ in throw TestFailure.trending },
            discover: { _ in self.page([self.item(2)]) },
            series: { _ in self.page([]) },
            movies: { _ in self.page([self.item(4)]) }
        )

        let shelves = try await catalog.shelves()
        #expect(shelves.map(\.id) == ["new-releases", "upcoming"])
    }

    @Test("only four failures fail Home; a successful empty response is a valid empty catalog")
    func allFailure() async throws {
        let failed = HomeDiscoveryCatalog(
            trending: { _, _ in throw TestFailure.trending },
            discover: { _ in throw TestFailure.releases },
            series: { _ in throw TestFailure.series },
            movies: { _ in throw TestFailure.upcoming }
        )
        do {
            _ = try await failed.shelves()
            Issue.record("expected the leading endpoint failure")
        } catch TestFailure.trending {
            // The first canonical row supplies the surfaced retry error.
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let emptySuccess = HomeDiscoveryCatalog(
            trending: { _, _ in self.page([]) },
            discover: { _ in throw TestFailure.releases },
            series: { _ in throw TestFailure.series },
            movies: { _ in throw TestFailure.upcoming }
        )
        #expect(try await emptySuccess.shelves().isEmpty)
    }

    @Test("caller cancellation is never converted into a partial Home result")
    func cancellation() async throws {
        let catalog = HomeDiscoveryCatalog(
            trending: { _, _ in try await delayedPage() },
            discover: { _ in try await delayedPage() },
            series: { _ in try await delayedPage() },
            movies: { _ in try await delayedPage() }
        )
        let task = Task { try await catalog.shelves() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private func delayedPage() async throws -> Page<MediaItem> {
        try await Task.sleep(for: .seconds(10))
        return page([item(1)])
    }
}

private actor QueryRecorder {
    private(set) var values: [DiscoverQuery] = []
    func record(_ query: DiscoverQuery) { values.append(query) }
}
