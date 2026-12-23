import Foundation
import Testing
@testable import DenKit

/// `TMDBClient.app` is the one way both Apple apps build their TMDB client, so the region can't be left out.
@Suite("TMDB app client region")
struct TMDBAppClientTests {
    private let empty = Data(#"{"page":1,"total_pages":1,"total_results":0,"results":[]}"#.utf8)
    private let edge = URL(string: "https://edge.example/tmdb/3")!

    private func client(_ mock: MockHTTPClient, chosen: String?, device: String?) -> TMDBClient {
        TMDBClient.app(
            httpClient: mock, apiKey: { "" }, watchRegion: { chosen }, language: { .english },
            edge: edge, member: { nil },
            metadataCache: TitleMetadataCacheClient(httpClient: mock, baseURL: URL(string: "https://edge.example")!),
            deviceRegion: { device }
        )
    }

    @Test("A service discover keeps its provider filter, pinned to the chosen region")
    func serviceDiscoverCarriesRegion() async throws {
        let mock = MockHTTPClient().on("/discover/movie", .ok(empty))
        _ = try await client(mock, chosen: "fi", device: "US").discover(DiscoverQuery(watchProviders: [8]))
        let url = try #require(mock.requestedURLs.last)
        #expect(url.contains("with_watch_providers=8"))
        #expect(url.contains("watch_region=FI"))
    }

    @Test("Upcoming asks for the chosen region's release dates")
    func upcomingCarriesRegion() async throws {
        let mock = MockHTTPClient().on("/movie/upcoming", .ok(empty))
        _ = try await client(mock, chosen: "SE", device: "US").movies(.upcoming)
        #expect(try #require(mock.requestedURLs.last).contains("region=SE"))
    }

    @Test("With no region chosen, the device's stands in")
    func deviceRegionFallback() async throws {
        let mock = MockHTTPClient().on("/discover/movie", .ok(empty))
        _ = try await client(mock, chosen: nil, device: "fi").discover(DiscoverQuery(watchProviders: [8]))
        let url = try #require(mock.requestedURLs.last)
        #expect(url.contains("with_watch_providers=8"))
        #expect(url.contains("watch_region=FI"))
    }

    @Test("The effective region: chosen, else device, uppercased; empty is none")
    func effectiveRegion() {
        #expect(TMDBClient.effectiveWatchRegion("se", device: "FI") == "SE")
        #expect(TMDBClient.effectiveWatchRegion(nil, device: "fi") == "FI")
        #expect(TMDBClient.effectiveWatchRegion("", device: "FI") == "FI")
        #expect(TMDBClient.effectiveWatchRegion(nil, device: nil) == nil)
    }
}
