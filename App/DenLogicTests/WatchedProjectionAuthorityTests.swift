import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Watched projection authority")
struct WatchedProjectionAuthorityTests {
    private static let base = 1_750_000_000.0
    private static func date(_ offset: Int) -> Date { Date(timeIntervalSince1970: base + Double(offset)) }
    private static func item(_ id: MediaIdentifier, _ title: String) -> MediaItem {
        MediaItem(identifier: id, title: title, overview: "", posterPath: "/\(id.id).jpg",
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    @Test("new content under retained Kid authority evaluates and reprojects only its title")
    func retainedAuthorityGatesNewEpisodeTitlesIncrementally() async throws {
        let existing = MediaIdentifier(990_010, .tv)
        let denied = MediaIdentifier(990_011, .tv)
        let approved = MediaIdentifier(990_012, .tv)
        let defaults = try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("authority-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let episodes = EpisodeProgressStore(path: path, defaults: defaults)
        func record(_ id: MediaIdentifier, title: String, at offset: Int) {
            episodes.record(
                series: id, season: 1, episode: 1, fraction: 0.4,
                seriesItem: Self.item(id, title),
                timeSeconds: 600, at: Self.date(offset), syncsSoon: false
            )
        }
        record(existing, title: "Existing", at: 1_000_000)
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 7, unknownRatings: .block),
            approved: [existing, approved]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let projection = WatchedProjection(episodes: episodes, library: library)
        #expect(Set(await projection.continueItems().map(\.id)) == [existing])
        let initialEvaluations = projection.presentationPermissionEvaluations
        let initialReprojections = projection.titleReprojections

        record(denied, title: "Denied arrival", at: 1_000_001)
        #expect(Set(await projection.continueItems().map(\.id)) == [existing])
        #expect(EpisodeProgressStore(path: path, defaults: defaults).isStarted(series: denied),
                "the denied title remains durable while its projection stays hidden")
        #expect(projection.presentationPermissionEvaluations == initialEvaluations + 1)
        #expect(projection.titleReprojections == initialReprojections + 1,
                "the existing title is neither re-evaluated nor reprojected")

        record(approved, title: "Approved arrival", at: 1_000_002)
        #expect(Set(await projection.continueItems().map(\.id)) == [existing, approved])
        #expect(projection.presentationPermissionEvaluations == initialEvaluations + 2)
        #expect(projection.titleReprojections == initialReprojections + 2,
                "the second content-only update touches only its newly observed title")
        #expect(projection.presentationAuthorityCaptures == 1,
                "content arrival does not impersonate an authority refresh")
    }

    @Test("new library records under retained Kid authority evaluate and reproject only their title")
    func retainedAuthorityGatesNewLibraryTitlesIncrementally() async throws {
        let denied = MediaIdentifier(990_020, .movie)
        let approved = MediaIdentifier(990_021, .movie)
        let episodes = EpisodeProgressStore(
            defaults: try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        )
        let library = LibraryModel(store: InMemoryLibraryStore())
        await library.refresh()
        let resolver = PairedTitleMetadataResolver()
        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 7, unknownRatings: .block), approved: [approved]
        )
        library.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let projection = WatchedProjection(episodes: episodes, library: library)
        _ = await projection.continueItems()
        let initialEvaluations = projection.presentationPermissionEvaluations
        let initialReprojections = projection.titleReprojections

        #expect(await library.addToWatchlist(Self.item(denied, "Denied sync")))
        _ = await projection.continueItems()
        #expect(await library.store.item(denied) != nil, "the raw convergence record remains durable")
        #expect(projection.watched?.watchlist.savedMovies.isEmpty == true)
        #expect(projection.presentationPermissionEvaluations == initialEvaluations + 1)
        #expect(projection.titleReprojections == initialReprojections + 1)

        #expect(await library.addToWatchlist(Self.item(approved, "Approved sync")))
        _ = await projection.continueItems()
        #expect(projection.watched?.watchlist.savedMovies.map(\.identifier) == [approved])
        #expect(projection.presentationPermissionEvaluations == initialEvaluations + 2)
        #expect(projection.titleReprojections == initialReprojections + 2,
                "neither content-only arrival reprojects a previously known title")
        #expect(projection.presentationAuthorityCaptures == 1)
    }
}
