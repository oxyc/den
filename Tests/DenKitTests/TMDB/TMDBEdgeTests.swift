import CryptoKit
import Foundation
import Testing
@testable import DenKit

@Suite("TMDB through den-edge")
struct TMDBEdgeTests {
    private let edge = URL(string: "http://edge.test:8094/tmdb/3")!
    private let page = Data(#"{"page":1,"total_pages":1,"results":[]}"#.utf8)

    @Test("asks den-edge first, with no key of this device's in the request")
    func test_edgeFirst() async throws {
        let mock = MockHTTPClient().on("edge.test", .ok(page))
        _ = try await TMDBClient(httpClient: mock, apiKey: { "mine" }, edge: edge).trending(.movie)
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.hasPrefix("http://edge.test:8094/tmdb/3/trending/movie/"))
        #expect(!url.contains("api_key"))
        #expect(mock.requestCount == 1)
    }

    @Test("proves library membership to den-edge without leaking it to TMDB fallback")
    func test_memberHeaderOnlyReachesEdge() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let mock = MockHTTPClient().on("edge.test", .status(503)).on("api.themoviedb.org", .ok(page))
        _ = try await TMDBClient(httpClient: mock, apiKey: { "mine" }, edge: edge,
                                 member: { keys }).trending(.movie)

        #expect(mock.allRequests.count == 2)
        #expect(mock.allRequests[0].value(forHTTPHeaderField: "x-den-library-member")
                == "\(keys.id):\(keys.member)")
        #expect(mock.allRequests[1].value(forHTTPHeaderField: "x-den-library-member") == nil,
                "the library credential must never reach api.themoviedb.org")
    }

    @Test("asks TMDB with this device's key when den-edge can't answer, and needs no key when it can")
    func test_fallback() async throws {
        let down = MockHTTPClient().on("edge.test", .status(503)).on("api.themoviedb.org", .ok(page))
        _ = try await TMDBClient(httpClient: down, apiKey: { "mine" }, edge: edge).trending(.movie)
        let url = try #require(down.lastRequest?.url?.absoluteString)
        #expect(url.hasPrefix("https://api.themoviedb.org/3/trending/movie/"))
        #expect(url.contains("api_key=mine"))

        let keyless = MockHTTPClient().on("edge.test", .ok(page))
        _ = try await TMDBClient(httpClient: keyless, apiKey: { "" }, edge: edge).trending(.movie)
        #expect(keyless.requestCount == 1)
    }

    @Test("a caller that went away is not asked of TMDB as well when its den-edge request ends")
    func test_cancelledCallerSkipsFallback() async throws {
        let mock = MockHTTPClient().on("edge.test", .failure(URLError(.cancelled))).on("api.themoviedb.org", .ok(page))
        let client = TMDBClient(httpClient: mock, apiKey: { "mine" }, edge: edge)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }   // cancelled before it asks, as a tab switch leaves it
            return try await client.trending(.movie)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(mock.requestedURLs.allSatisfy { !$0.contains("api.themoviedb.org") }, "\(mock.requestedURLs)")
    }

    @Test("a failing den-edge is answered with the disk cache's stale copy while stale-if-error lasts, then fails")
    func test_staleCopyStandsInForAFailingEdge() async throws {
        let clock = TestTimeSource()
        let mock = MockHTTPClient().onSequence("edge.test", [
            MockHTTPClient.Stub.ok(page).with(headers: ["Cache-Control": "max-age=60"]), .status(503)])
        let store = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("den-tmdb-edge-\(UUID().uuidString)"), time: clock)
        let client = TMDBClient(httpClient: CachingHTTPClient(wrapping: mock, store: store, ttl: 60),
                                apiKey: { "" }, edge: edge)
        _ = try await client.trending(.movie)

        clock.advance(by: 3600)   // past max-age and the 60 s stale-while-revalidate fallback
        #expect(try await client.trending(.movie).page == 1)
        #expect(mock.requestCount == 2, "the origin was asked, and its 503 covered by the stored copy")

        clock.advance(by: .days(8))   // past the week-long stale-if-error floor
        await #expect(throws: TMDBError.server(status: 503)) { _ = try await client.trending(.movie) }
    }
}
