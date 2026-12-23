import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("IDResolver")
struct IDResolverTests {
    /// Fake external-id source with a call counter (for cache assertions).
    final class FakeSource: ExternalIDSource, @unchecked Sendable {
        private let map: [MediaIdentifier: IMDbID?]
        private let count = Mutex(0)
        init(_ map: [MediaIdentifier: IMDbID?]) { self.map = map }
        var callCount: Int { count.withLock { $0 } }
        func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs {
            count.withLock { $0 += 1 }
            return ExternalIDs(imdb: map[id, default: nil])
        }
    }

    @Test("resolves a movie to its IMDb id")
    func test_movie() async throws {
        let source = FakeSource([MediaIdentifier(550, .movie): IMDbID("tt0137523")])
        let resolution = try await IDResolver(source: source).resolveMovie(MediaIdentifier(550, .movie))
        #expect(resolution == .resolved(.movie(IMDbID("tt0137523")!)))
        if case .resolved(let streamID) = resolution { #expect(streamID.stremioID == "tt0137523") }
    }

    @Test("missing imdb_id → discovery-only (noIMDb)")
    func test_noIMDb() async throws {
        let source = FakeSource([MediaIdentifier(999, .movie): nil])
        let resolution = try await IDResolver(source: source).resolveMovie(MediaIdentifier(999, .movie))
        #expect(resolution == .noIMDb)
    }

    @Test("resolves an episode to series-imdb:S:E")
    func test_episode() async throws {
        let series = MediaIdentifier(1399, .tv)
        let source = FakeSource([series: IMDbID("tt0944947")])
        let resolution = try await IDResolver(source: source).resolveEpisode(seriesID: series, season: 1, episode: 2)
        #expect(resolution == .resolved(.episode(series: IMDbID("tt0944947")!, season: 1, episode: 2)))
        if case .resolved(let streamID) = resolution {
            #expect(streamID.stremioID == "tt0944947:1:2")
            #expect(streamID.mediaType == .tv)
        }
    }

    // `external_ids` is kept by the TMDB disk cache beneath the source; a memo here would be a third copy.
    @Test("asks the source on every lookup — the caching lives in the HTTP layer")
    func test_noOwnCache() async throws {
        let series = MediaIdentifier(1399, .tv)
        let source = FakeSource([series: IMDbID("tt0944947")])
        let resolver = IDResolver(source: source)
        _ = try await resolver.resolveEpisode(seriesID: series, season: 1, episode: 1)
        _ = try await resolver.resolveEpisode(seriesID: series, season: 1, episode: 2)
        #expect(source.callCount == 2)
    }

    /// Focus resting on a poster resolves its trailer and its sources at the same moment, each through its own
    /// `IDResolver` over the app's one `TMDBClient`. The device log prints a `GET …/external_ids` line per caller,
    /// two at the same millisecond, but only one request may reach the network, and a later lookup none.
    @Test("the trailer's and the sources' lookups of one title share one external_ids request")
    func test_concurrentLookupsShareOneRequest() async throws {
        let gate = GatedHTTPClient(headers: ["Cache-Control": "max-age=2592000"],
                                   body: Data(#"{"imdb_id":"tt0137523"}"#.utf8))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("den-ids-\(UUID().uuidString)")
        let cached = CachingHTTPClient(wrapping: gate, store: DiskCacheStore(directory: directory), ttl: 86_400)
        let tmdb = TMDBClient(httpClient: cached, apiKey: "k")
        let movie = MediaIdentifier(550, .movie)
        let expected = IDResolution.resolved(.movie(IMDbID("tt0137523")!))

        async let trailer = IDResolver(source: tmdb).resolveMovie(movie)
        async let sources = IDResolver(source: tmdb).resolveMovie(movie)
        var tries = 0
        while gate.hits < 1, tries < 1_000 {
            tries += 1
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(50))   // time for the second lookup to join the flight
        gate.release()
        #expect(try await trailer == expected)
        #expect(try await sources == expected)
        #expect(gate.hits == 1)

        #expect(try await IDResolver(source: tmdb).resolveMovie(movie) == expected)
        #expect(gate.hits == 1, "a later lookup within max-age is answered from the disk cache")
    }
}
