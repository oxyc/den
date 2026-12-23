import DenKit
import Foundation
import Observation
import Testing
@testable import Den

/// What screens read while they render: each must be cheap, and must not make a view redraw for a change it does
/// not show.
@MainActor
@Suite("Render paths")
struct RenderPathTests {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var value: Bool { lock.withLock { raised } }
        func set() { lock.withLock { raised = true } }
    }

    /// Whether reading `read` registers an observation that `change` then fires.
    private func redraws(_ read: () -> Void, after change: () async -> Void) async -> Bool {
        let fired = Flag()
        withObservationTracking { read() } onChange: { fired.set() }
        await change()
        return fired.value
    }

    // MARK: Billboard art

    @Test("a billboard draws TMDB's original only on a 4K display and only while its tab is on screen")
    func billboardBackdropSize() {
        #expect(DenImagePipeline.billboardBackdropSize(displayScale: 2, onScreen: true) == .original)
        #expect(DenImagePipeline.billboardBackdropSize(displayScale: 2, onScreen: false) == .w1280)
        #expect(DenImagePipeline.billboardBackdropSize(displayScale: 1, onScreen: true) == .w1280)
        #expect(DenImagePipeline.billboardBackdropSize(displayScale: 1, onScreen: false) == .w1280)
    }

    @Test("poster source selection is the native equivalent of srcset")
    func posterSourceSize() {
        #expect(DenImagePipeline.posterSize(displayWidth: 132, displayScale: 3) == .w500)
        #expect(DenImagePipeline.posterSize(displayWidth: 164, displayScale: 2) == .w342)
        #expect(DenImagePipeline.posterSize(displayWidth: 220, displayScale: 1) == .w342)
        #expect(DenImagePipeline.posterSize(displayWidth: nil, displayScale: 3) == .w500)
        #expect(DenImagePipeline.posterSize(displayWidth: 900, displayScale: 3) == .w500)
        #expect(DenImagePipeline.railPosterSize(displayWidth: 132, displayScale: 3) == .w342)
        #expect(DenImagePipeline.railPosterSize(displayWidth: 164, displayScale: 2) == .w342)
        #expect(DenImagePipeline.railPosterSize(displayWidth: 220, displayScale: 3) == .w500)
    }

    @Test("a visible poster derives a stable CDN request from its view's display scale")
    func visiblePosterDisplayScale() throws {
        let item = MediaItem(
            identifier: MediaIdentifier(1, .movie), title: "Poster", overview: "",
            posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let oneX = try #require(PosterCard.posterURL(item, images: TMDBImage(), width: 220, displayScale: 1))
        let repeated = PosterCard.posterURL(item, images: TMDBImage(), width: 220, displayScale: 1)
        let twoX = try #require(PosterCard.posterURL(item, images: TMDBImage(), width: 220, displayScale: 2))

        #expect(oneX.path.contains("/w342/"))
        #expect(repeated == oneX, "an unchanged view scale keeps the same request and cache URL")
        #expect(twoX.path.contains("/w500/"))
    }

    /// Whether a surface has kept an answer decides whether Browse opens on the billboard's reserved height, so the
    /// session's copy must answer exactly as defaults did: anything under the key counts, decodable or not.
    @Test("a kept answer counts while anything is stored under its key, read once per session")
    func keptAnswerExistence() {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let defaults = AppEnvironment.current.defaultsSuite
        let key = "den.featured.v4.fresh.home"
        defaults.set(Data("not slides".utf8), forKey: key)
        defer { defaults.removeObject(forKey: key) }
        let ranking = FeaturedRanking(surface: .home, app: app)
        #expect(ranking.hasKept)
        #expect(ranking.kept().items.isEmpty)
        defaults.removeObject(forKey: key)
        #expect(ranking.hasKept, "the session's copy answers; defaults are not read again in body")
    }

    // MARK: Derived lists

    @Test("an unchanged input hands back the same output array, and a changed one derives again")
    func derivedKeepsItsOutput() {
        let derived = Derived<[Int], [Int]>()
        var derivations = 0
        let double = { (input: [Int]) -> [Int] in derivations += 1; return input.map { $0 * 2 } }
        let input = [1, 2, 3]
        let first = derived(input, double)
        let again = derived(input, double)
        let equalCopy = derived(Array(input), double)
        #expect(derivations == 1, "the same input, or an equal one, is not derived again")
        first.withUnsafeBufferPointer { a in
            again.withUnsafeBufferPointer { b in #expect(a.baseAddress == b.baseAddress, "the very same storage") }
            equalCopy.withUnsafeBufferPointer { c in #expect(a.baseAddress == c.baseAddress) }
        }
        #expect(derived([1, 2, 3, 4], double) == [2, 4, 6, 8])
        #expect(derivations == 2)
    }

    // MARK: Detail's series state

    private func season(_ n: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(n), seasonNumber: n, name: "", overview: "", posterPath: nil, episodeCount: episodes,
               airDate: nil)
    }

    private func series(_ id: MediaIdentifier) -> MediaDetail {
        MediaDetail(identifier: id, title: "Show", overview: "", tagline: nil, posterPath: "/p.jpg",
                    backdropPath: nil, voteAverage: 8, releaseDate: nil, genres: [], runtime: nil,
                    status: nil, homepage: nil, seasons: [season(1, 3), season(2, 2)])
    }

    private func store() throws -> EpisodeProgressStore {
        EpisodeProgressStore(defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")),
                             now: { Date(timeIntervalSince1970: 1_000) })
    }

    @Test("the series state is the newest mark's season and the watched tally, in one read")
    func seriesProgressSnapshot() throws {
        let store = try store()
        let id = MediaIdentifier(70, .tv)
        store.record(series: id, season: 1, episode: 1, fraction: 1, at: Date(timeIntervalSince1970: 100))
        store.record(series: id, season: 2, episode: 1, fraction: 0.4, at: Date(timeIntervalSince1970: 300))
        store.record(series: id, season: 1, episode: 2, fraction: 1, at: Date(timeIntervalSince1970: 200))
        store.record(series: MediaIdentifier(70, .movie), season: 9, episode: 9, fraction: 1,
                     at: Date(timeIntervalSince1970: 900))

        let snapshot = store.seriesProgress(id, seasons: series(id).seasons, lastAired: nil)
        #expect(snapshot.latestSeason == 2)
        #expect(snapshot.state.watchedCount == 2 && snapshot.state.totalCount == 5)
    }

    @Test("Detail redraws for a save to its own series, and not for one to another series")
    func detailFollowsOnlyItsSeries() async throws {
        let store = try store()
        let shown = MediaIdentifier(70, .tv), other = MediaIdentifier(71, .tv)
        let detail = series(shown)
        let follower = DetailSeriesProgress()
        #expect(follower.snapshot(detail, in: store).latestSeason == nil)
        await follower.following?.value

        let unrelated = await redraws({ _ = follower.snapshot(detail, in: store) }, after: {
            store.record(series: other, season: 1, episode: 1, fraction: 0.5)
            await follower.following?.value
        })
        #expect(!unrelated, "another series' save leaves the page alone")

        let related = await redraws({ _ = follower.snapshot(detail, in: store) }, after: {
            store.record(series: shown, season: 1, episode: 2, fraction: 1)
            await follower.following?.value
        })
        #expect(related)
        #expect(follower.snapshot(detail, in: store).latestSeason == 1)
        #expect(follower.snapshot(detail, in: store).state.watchedCount == 1)
    }

    @Test("reading the series state does not observe the episode store")
    func detailDoesNotObserveTheStore() async throws {
        let store = try store()
        let detail = series(MediaIdentifier(70, .tv))
        let follower = DetailSeriesProgress()
        _ = follower.snapshot(detail, in: store)
        await follower.following?.value
        let fired = Flag()
        // Only the follower's own revision may be read; a mark written anywhere must not reach this reader directly.
        withObservationTracking { _ = follower.snapshot(detail, in: store) } onChange: { fired.set() }
        store.record(series: MediaIdentifier(99, .tv), season: 1, episode: 1, fraction: 0.2)
        #expect(!fired.value)
        await follower.following?.value
    }

    // MARK: Home under a title page

    @Test("Home publishes nothing while off screen, and applies what changed once, on its return")
    func homeHoldsWhileHidden() async throws {
        let library = LibraryModel(store: InMemoryLibraryStore())
        let preferences = UserPreferences(defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)")))
        let home = HomeModel(discovery: MockDiscovery(), preferences: preferences, library: library,
                             episodeProgress: try store())
        await home.load()
        let title = MediaItem(identifier: MediaIdentifier(77, .movie), title: "Added", overview: "",
                              posterPath: "/a.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil)
        #expect(!home.watchlistItems.contains { $0.identifier == title.identifier })

        home.onScreen = false   // a title page pushed over Home
        let drawn = { _ = home.state; _ = home.watchlistItems; _ = home.continueItems; _ = home.catalog
            _ = home.comingServices; _ = home.filteredToEmpty }
        let redrew = await redraws(drawn, after: {
            await library.toggleWatchlist(title)
            home.refilter()   // what the library gate or Home's own load would ask for
            await home.refreshComingSoon()
        })
        #expect(!redrew, "nothing Home draws changes while it is covered")
        #expect(!home.watchlistItems.contains { $0.identifier == title.identifier })

        home.onScreen = true    // the title page popped: Home's appearance refilters
        home.refilter()
        #expect(home.watchlistItems.contains { $0.identifier == title.identifier })
    }

    // MARK: Ratings

    @Test("a poster's rating badge redraws for its own title's ratings, not for another title's")
    func ratingBadgeFollowsOnlyItsTitle() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        let shown = MediaIdentifier(5, .movie), opened = MediaIdentifier(6, .movie)
        let ratings = Ratings(imdb: 7.9, imdbVotes: nil, rottenTomatoes: nil, metacritic: nil)

        let unrelated = await redraws({ _ = app.ratings(for: shown) }, after: { app.cacheRatings(ratings, for: opened) })
        #expect(!unrelated, "opening another title's page leaves this badge alone")

        let related = await redraws({ _ = app.ratings(for: shown) }, after: { app.cacheRatings(ratings, for: shown) })
        #expect(related)
        #expect(app.ratings(for: shown) == ratings)

        let again = await redraws({ _ = app.ratings(for: shown) }, after: { app.cacheRatings(ratings, for: shown) })
        #expect(!again, "the same ratings fetched again redraw nothing")
    }

    // MARK: Labels

    private final class LabelServer: HTTPClient, @unchecked Sendable {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let body = #"{"labels":[{"primaryGenre":"Crime","animated":false,"subgenres":[],"moods":[]}]}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                     headerFields: nil)!)
        }
    }

    @Test("labels already known are not published again")
    func labelsAssignedOnlyOnChange() async {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]))
        app.atlas = AtlasIndex(httpClient: LabelServer(), baseURL: URL(string: "https://atlas.example")!,
                               policy: app.atlasPolicy)
        let title = MediaIdentifier(5, .movie)
        let learned = await redraws({ _ = app.indexLabels }, after: { await app.ensureLabels(for: [title]) })
        #expect(learned)
        #expect(app.indexLabels[title]?.primaryGenre == "Crime")

        let again = await redraws({ _ = app.indexLabels }, after: { await app.ensureLabels(for: [title]) })
        #expect(!again, "a Detail page or a row page asking about known titles redraws nothing")
    }
}
