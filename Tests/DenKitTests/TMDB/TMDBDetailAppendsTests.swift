import Foundation
import Testing
@testable import DenKit

/// den-edge asks TMDB for a title's detail once, with every sub-request any client appends, and answers every later
/// detail question for that title from it — but only a question whose `append_to_response` it wholly covers. A TV
/// detail request that appends anything else misses that entry and costs a TMDB fetch of its own every time.
@Suite("TMDBClient detail appends stay within den-edge's one-fetch-per-title set")
struct TMDBDetailAppendsTests {
    /// Copies of den-edge's `MOVIE_APPENDS` / `TV_APPENDS` (den-edge `src/tmdb.rs`). A change to either side
    /// must change both: add the TV's new sub-request to den-edge's list first.
    private static let edgeMovieAppends: Set<String> =
        ["credits", "external_ids", "recommendations", "release_dates", "videos", "watch/providers"]
    private static let edgeTVAppends: Set<String> = [
        "aggregate_credits", "content_ratings", "credits", "external_ids", "recommendations", "videos", "watch/providers",
    ]

    private func appends(_ call: (TMDBClient) async throws -> Void) async throws -> Set<String> {
        let http = MockHTTPClient()
        let client = TMDBClient(httpClient: http, apiKey: { "" }, edge: URL(string: "https://edge.test/tmdb/3")!)
        try? await call(client)
        let request = try #require(http.lastRequest?.url)
        let value = URLComponents(url: request, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "append_to_response" }?.value
        return Set(try #require(value).split(separator: ",").map(String.init))
    }

    @Test("the TV's detail and title-screen requests append exactly these, all within den-edge's set")
    func test_appendsPinned() async throws {
        let movie = MediaIdentifier(550, .movie), series = MediaIdentifier(1399, .tv)
        let movieDetail = try await appends { _ = try await $0.detail(movie) }
        let movieFull = try await appends { _ = try await $0.fullDetail(movie) }
        let tvDetail = try await appends { _ = try await $0.detail(series) }
        let tvFull = try await appends { _ = try await $0.fullDetail(series) }

        #expect(movieDetail == ["release_dates", "watch/providers"])
        #expect(movieFull == ["release_dates", "watch/providers", "credits", "recommendations", "videos"])
        #expect(tvDetail == ["content_ratings", "watch/providers", "external_ids"])
        #expect(tvFull == ["content_ratings", "watch/providers", "external_ids", "credits", "recommendations", "videos"])

        #expect(movieDetail.union(movieFull).isSubset(of: Self.edgeMovieAppends))
        #expect(tvDetail.union(tvFull).isSubset(of: Self.edgeTVAppends))
    }
}
