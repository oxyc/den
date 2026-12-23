import Foundation
import Testing
@testable import DenKit

/// Live-smoke drift watch (TESTING §5, §10): hits the *real* TMDB API to detect
/// schema drift. Gated off on PRs — runs only nightly with `RUN_LIVE_SMOKE=1` and a
/// `TMDB_API_KEY` in the environment. Asserts **shape, not data**.
@Suite("TMDB live smoke", .tags(.liveSmoke), .enabled(if: LiveSmoke.isEnabled))
struct TMDBLiveSmokeTests {
    private func liveClient() throws -> TMDBClient {
        let key = try #require(ProcessInfo.processInfo.environment["TMDB_API_KEY"],
                               "set TMDB_API_KEY for live smoke")
        return TMDBClient(httpClient: URLSession(configuration: .ephemeral), apiKey: key)
    }

    @Test("live /movie/550 still matches the model")
    func test_tmdb_liveSmokeSchemaHolds() async throws {
        let detail = try await liveClient().detail(MediaIdentifier(550, .movie))
        #expect(detail.title.isEmpty == false)
        #expect(detail.runtime ?? 0 > 0)
    }

    @Test("live multi-search still parses")
    func test_tmdb_liveSearchParses() async throws {
        let page = try await liveClient().searchMulti(query: "matrix")
        #expect(page.items.isEmpty == false)
    }
}
