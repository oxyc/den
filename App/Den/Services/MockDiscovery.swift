import DenKit
import Foundation

/// Process-local UI-test fault: the first second-page request fails, then the same page succeeds. Each UI-test
/// launch drives one route, keeping both Search and PosterRow recovery on their production models and views.
actor MockBrowsePageFailure {
    private var failed = false

    func shouldFail(page: Int) -> Bool {
        guard page == 2, !failed else { return false }
        failed = true
        return true
    }
}

/// Deterministic, offline discovery for `--uitesting` snapshots + XCUITests.
/// No network, stable order, no real keys (TESTING §1, §13).
struct MockDiscovery: Discovery {
    /// Told each query `search` answers, so a test can count the searches a stretch of typing started.
    var onSearch: (@Sendable (String) -> Void)?
    var browsePageFailure: MockBrowsePageFailure?
    /// A production-shaped Person-only failure for the role-aware metadata recovery journey. Other discovery
    /// remains live so the test proves this route's classification rather than inheriting a global empty shell.
    var personFailure: TMDBError?

    private func item(_ id: Int, _ type: MediaType, _ title: String, _ year: String, _ vote: Double,
                      _ genres: [Int] = []) -> MediaItem {
        MediaItem(
            identifier: MediaIdentifier(id, type), title: title,
            overview: "A mock \(type.displayName.lowercased()) for deterministic UI tests.",
            posterPath: "/mock\(id).jpg", backdropPath: nil, voteAverage: vote,
            releaseDate: ISO8601DateFormatter().date(from: "\(year)-01-01T00:00:00Z"), genreIDs: genres)
    }

    private var sampleMovies: [MediaItem] {
        [item(1, .movie, "Mock Heat", "1995", 8.3),
         item(2, .movie, "Mock Drive", "2011", 7.8),
         item(3, .movie, "Mock Arrival", "2016", 7.6)]
    }
    private var sampleSeries: [MediaItem] {
        [item(101, .tv, "Mock Severance", "2022", 8.7),
         item(102, .tv, "Mock Andor", "2022", 8.4)]
    }

    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow,
                  page: Int) async throws -> Page<MediaItem> {
        Page(items: mediaType == .tv ? sampleSeries : sampleMovies, page: 1, totalPages: 1)
    }

    func homeRows() async throws -> [MediaRow] {
        [MediaRow(id: "trending", heading: .fixed("shelf.trending_week", "Trending This Week"), items: sampleMovies),
         MediaRow(id: "new-releases", heading: .fixed("shelf.new_releases", "New Releases"), items: sampleMovies),
         MediaRow(id: "top-series", heading: .fixed("shelf.top_rated_series", "Top Rated Series"), items: sampleSeries),
         MediaRow(id: "recipe-romantic-comedy",
                  heading: .category("recipe", label: "Romantic Comedy", mediaType: .movie,
                                     fallback: "Romantic Comedy"), items: sampleMovies),
         MediaRow(id: "recipe-nordic-noir",
                  heading: .category("recipe", label: "Nordic Noir", mediaType: .tv,
                                     fallback: "Nordic Noir"), items: sampleMovies)]
    }
    func homeRecipeRows() async -> [MediaRow] { [] }   // mock recipes already live in homeRows above
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        Page(items: sampleMovies, page: 1, totalPages: 1)
    }
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
        Page(items: sampleSeries, page: 1, totalPages: 1)
    }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] {
        if let browsePageFailure, await browsePageFailure.shouldFail(page: page) {
            throw TMDBError.transport("controlled browse page failure")
        }
        // Distinct items per page (5 pages, then empty) so the genre-browse infinite scroll is
        // deterministically testable — paging down keeps surfacing new posters until exhausted.
        guard page <= 5 else { return [] }
        let base = (mediaType == .movie ? 1000 : 2000) + page * 20
        return (0..<20).map { offset in
            item(base + offset, mediaType, "Mock Genre \(base + offset)", "2020", 7.0, [genreID])
        }
    }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] {
        // A bare single-genre query is the genre-browse path → same deterministic items as discover(genreID:)
        // so the infinite-scroll tests keep their stable ids.
        if query.genres.count == 1, query.keywords.isEmpty, query.originCountry.isEmpty, query.originalLanguage == nil {
            return try await discover(genreID: query.genres[0], mediaType: query.mediaType, page: page)
        }
        // Recipe query → distinct items keyed by the query so recipe rows are non-empty + deterministic.
        guard page <= 5 else { return [] }
        let seed = (query.genres.first ?? 0) + (query.voteCountGte ?? 0) + (query.keywords.first ?? 0)
        let base = 3000 + seed + page * 20
        return (0..<10).map { offset in
            item(base + offset, query.mediaType, "Mock Recipe \(base + offset)", "2021", 7.2)
        }
    }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] {
        if let browsePageFailure, await browsePageFailure.shouldFail(page: page) {
            throw TMDBError.transport("controlled related page failure")
        }
        // Distinct items per page (5 pages, then empty) so "More Like This" infinite scroll is testable.
        guard page <= 5 else { return [] }
        let base = 5000 + page * 20
        return (0..<20).map { offset in
            item(base + offset, identifier.mediaType, "Mock Related \(base + offset)", "2022", 7.4)
        }
    }
    func mediaItem(for id: MediaIdentifier) async -> MediaItem? {
        item(id.id.rawValue, id.mediaType, "Mock Title \(id.id.rawValue)", "2020", 7.0)
    }
    func search(_ query: String) async throws -> [SearchItem] {
        onSearch?(query)
        return sampleMovies.map { .media($0) }
            + [.person(Person(id: TMDBID(900), name: "Mock Pitt", biography: "Bio.",
                              profilePath: nil, knownForDepartment: "Acting", birthday: nil, placeOfBirth: nil))]
    }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle {
        // Series get 8 seasons so the season-tab strip has enough to OVERFLOW (a segmented control
        // would truncate every label to "S…"; the scrolling strip shows full names).
        let seasons: [Season] = id.mediaType == .tv
            ? (1...8).map { n in
                Season(id: TMDBID(9000 + n), seasonNumber: n, name: "Season \(n)", overview: "",
                       posterPath: nil, episodeCount: 2, airDate: nil)
            }
            : []
        let detail = MediaDetail(
            identifier: id, title: "Mock Heat", overview: "A crew of expert thieves.",
            tagline: "A Los Angeles crime saga.", posterPath: nil, backdropPath: nil,
            voteAverage: 8.3, releaseDate: nil,
            genres: [Genre(id: 80, name: "Crime"), Genre(id: 18, name: "Drama")],
            runtime: 170, status: "Released", homepage: nil, seasons: seasons)
        // 12 cast (enough to reproduce horizontal-focus-entry bugs in the cast row).
        let credits = Credits(
            // The paging-failure journey targets the production recommendation row; omit the twelve
            // deterministic filmography shelves in that one fixture mode so remote traversal does not
            // dominate or time out the recovery assertion.
            cast: browsePageFailure == nil ? (0..<12).map { i in
                CastMember(id: TMDBID(500 + i), name: "Mock Cast \(i)", character: "Role \(i)",
                           profilePath: nil, order: i)
            } : [],
            crew: browsePageFailure == nil
                ? [CrewMember(id: TMDBID(600), name: "Mock Mann", job: "Director",
                              department: "Directing", profilePath: nil)] : [])
        return DetailBundle(detail: detail, credits: credits, related: sampleMovies,
                            imdb: IMDbID("tt0113277"), trailerKey: "mockTRAILER")
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] {
        [Episode(id: TMDBID(9101), episodeNumber: 1, seasonNumber: season, name: "Mock Pilot",
                 overview: "The first episode.", stillPath: nil, airDate: nil, runtime: 50, voteAverage: 8.0),
         Episode(id: TMDBID(9102), episodeNumber: 2, seasonNumber: season, name: "Mock Episode 2",
                 overview: "More mock.", stillPath: nil,
                 airDate: ISO8601DateFormatter().date(from: "2999-06-30T00:00:00Z"),   // unreleased → shows its air date
                 runtime: 48, voteAverage: 7.8)]
    }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        if let personFailure { throw personFailure }
        let person = Person(id: id, name: "Mock Pitt", biography: "A mock actor.", profilePath: nil,
                            knownForDepartment: "Acting", birthday: nil, placeOfBirth: "Mockville")
        let films = sampleMovies.map { FilmographyEntry(item: $0, role: "Self", department: "Acting") }
            + [FilmographyEntry(item: sampleSeries[0], role: "Director", department: "Directing")]
        return (person, films)
    }
}

/// Returns nothing → drives the empty state (XCUITest `--mock-mode empty`).
struct EmptyDiscovery: Discovery {
    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow,
                  page: Int) async throws -> Page<MediaItem> { Page(items: [], page: 1, totalPages: 1) }
    func homeRows() async throws -> [MediaRow] { [] }
    func homeRecipeRows() async -> [MediaRow] { [] }
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> {
        Page(items: [], page: 1, totalPages: 1)
    }
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> {
        Page(items: [], page: 1, totalPages: 1)
    }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { [] }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { [] }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] { [] }
    func search(_ query: String) async throws -> [SearchItem] { [] }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { try await MockDiscovery().detail(id) }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) {
        try await MockDiscovery().person(id)
    }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { [] }
}

/// Always throws → drives the error state + Retry (XCUITest `--mock-mode error`).
struct FailingDiscovery: Discovery {
    private var failure: TMDBError {
        ProcessInfo.processInfo.arguments.contains("--mock-rate-limited")
            ? .rateLimited(retryAfter: 30)
            : .transport("mock failure")
    }

    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow,
                  page: Int) async throws -> Page<MediaItem> { throw failure }
    func homeRows() async throws -> [MediaRow] { throw failure }
    func homeRecipeRows() async -> [MediaRow] { [] }
    func movies(_ catalog: TMDBClient.MovieCatalog, page: Int) async throws -> Page<MediaItem> { throw failure }
    func series(_ catalog: TMDBClient.SeriesCatalog, page: Int) async throws -> Page<MediaItem> { throw failure }
    func discover(genreID: Int, mediaType: MediaType, page: Int) async throws -> [MediaItem] { throw failure }
    func discover(_ query: DiscoverQuery, page: Int) async throws -> [MediaItem] { throw failure }
    func recommendations(_ identifier: MediaIdentifier, page: Int) async throws -> [MediaItem] { throw failure }
    func search(_ query: String) async throws -> [SearchItem] { throw failure }
    func detail(_ id: MediaIdentifier) async throws -> DetailBundle { throw failure }
    func person(_ id: TMDBID) async throws -> (person: Person, filmography: [FilmographyEntry]) { throw failure }
    func episodes(seriesID: TMDBID, season: Int) async throws -> [Episode] { throw failure }
}

/// Deterministic IMDb rating for UI tests (M1-03) — the detail badge shows this when the mock
/// detail's imdb id resolves, proving the IMDb path renders (not the TMDB vote).
struct MockRatings: RatingsProviding {
    func ratings(for imdb: IMDbID) async -> Ratings? {
        Ratings(imdb: 8.8, imdbVotes: 1_234_567, rottenTomatoes: 91, metacritic: 84)
    }
}

/// Deterministic content warnings for UI tests (CW-01) — one confirmed non-spoiler warning so the
/// Detail "Content Warnings" section renders, plus a spoiler one that must stay hidden by default.
struct MockContentWarnings: ContentWarningsProviding {
    func warnings(title: String, year: Int?, imdb: IMDbID) async -> ContentWarnings? {
        ContentWarnings(dddMediaID: 1, all: [
            ContentWarning(id: 153, topic: "Does the dog die", summary: "dogs dying",
                           category: "Animal Death", yes: 202, no: 11, isSpoiler: false),
            ContentWarning(id: 91, topic: "Does a child die", summary: "a child dying",
                           category: "Death", yes: 190, no: 6, isSpoiler: true),
        ])
    }
}

/// Deterministic reco tier for UI tests (M4-06) — returns a couple of titles so the
/// "You Might Also Like" Home row renders from the seeded library.
struct MockRecoProvider: RecoProvider {
    var tier: RecoTier { .tmdb }
    func isAvailable() async -> Bool { true }
    /// Recommendations are **seed-dependent**: every reco surface on Home dedupes its items against the
    /// rows above it, so a provider that returned one fixed set for every seed made all but the first row
    /// collapse to empty — "You Might Also Like" in particular could never render, because it aggregates
    /// the same per-seed calls that "Because you watched" already consumed. Keying the ids off the seed
    /// models the real thing (different titles recommend different films) and lets the dedupe be exercised
    /// instead of short-circuited.
    func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>, limit: Int) async -> [MediaItem] {
        let base = 7000 + seed.id.rawValue * 10
        return (0..<2).map { offset in
            MediaItem(identifier: MediaIdentifier(base + offset, .movie),
                      title: "Reco \(base + offset)", overview: "",
                      posterPath: "/reco\(base + offset).jpg", backdropPath: nil, voteAverage: 7.6,
                      releaseDate: ISO8601DateFormatter().date(from: "2015-01-01T00:00:00Z"))
        }
        .filter { !excluding.contains($0.identifier) }
    }
}
