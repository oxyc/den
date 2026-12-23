import Foundation
import Testing
@testable import DenKit

@Suite("Ratings (OMDb, through den-edge)")
struct RatingsTests {
    private let edge = URL(string: "http://edge.test:8094")!
    private let fightClub = IMDbID("tt0137523")!

    private func client(_ mock: MockHTTPClient, key: String = "omdb-key") -> RatingsClient {
        RatingsClient(httpClient: mock, baseURL: edge, apiKey: { key })
    }

    @Test("decodes IMDb rating, votes, RT and Metacritic")
    func test_ratings_decodeFull() throws {
        let wire = try JSONDecoder().decode(OMDbWire.Response.self, from: try Fixtures.data("omdb/omdb_fightclub.json"))
        let r = wire.toRatings()
        #expect(r.imdb == 8.4)
        #expect(r.imdbVotes == 2_400_123)
        #expect(r.rottenTomatoes == 79)
        #expect(r.metacritic == 66)
        #expect(r.imdbDisplay == "8.4")
    }

    @Test("N/A values decode to nil, not zero")
    func test_ratings_partial() throws {
        let wire = try JSONDecoder().decode(OMDbWire.Response.self, from: try Fixtures.data("omdb/omdb_partial.json"))
        let r = wire.toRatings()
        #expect(r.imdb == nil)
        #expect(r.imdbVotes == nil)
        #expect(r.rottenTomatoes == nil)
        #expect(r.imdbDisplay == nil)
    }

    @Test("asks den-edge for the title, with this TV's key only when it has one")
    func test_ratings_clientFetch() async throws {
        let mock = MockHTTPClient().on("/ratings/imdb/", .ok(try Fixtures.data("omdb/omdb_fightclub.json")))
        let r = try await client(mock).ratings(for: fightClub)
        #expect(r.imdb == 8.4)
        let request = try #require(mock.lastRequest)
        #expect(request.url?.absoluteString == "http://edge.test:8094/ratings/imdb/tt0137523")
        #expect(request.value(forHTTPHeaderField: "X-API-KEY") == "omdb-key")

        let keyless = MockHTTPClient().on("/ratings/imdb/", .ok(try Fixtures.data("omdb/omdb_fightclub.json")))
        _ = try await client(keyless, key: "").ratings(for: fightClub)
        #expect(keyless.lastRequest?.value(forHTTPHeaderField: "X-API-KEY") == nil)
    }

    @Test("OMDb's Response:False, or nothing den-edge may give, maps to .notFound")
    func test_ratings_notFound() async throws {
        let unknown = MockHTTPClient().on("/ratings/", .ok(try Fixtures.data("omdb/omdb_notfound.json")))
        await #expect(throws: RatingsError.notFound) {
            _ = try await client(unknown).ratings(for: IMDbID("tt9999999")!)
        }
        let uncached = MockHTTPClient().on("/ratings/", .status(404))
        await #expect(throws: RatingsError.notFound) {
            _ = try await client(uncached).ratings(for: fightClub)
        }
    }

    @Test("http error surfaces as .http")
    func test_ratings_httpError() async throws {
        let mock = MockHTTPClient().on("/ratings/", .status(503))
        await #expect(throws: RatingsError.http(503)) {
            _ = try await client(mock).ratings(for: fightClub)
        }
    }

    @Test("a key check is den-edge's /ratings/check with the key; a refusal is .http(401)")
    func test_check() async throws {
        let good = MockHTTPClient().on("/ratings/check", .status(204))
        try await client(good).check(key: "omdb-key")
        #expect(good.lastRequest?.value(forHTTPHeaderField: "X-API-KEY") == "omdb-key")

        let bad = MockHTTPClient().on("/ratings/check", .status(401))
        await #expect(throws: RatingsError.http(401)) { try await client(bad).check(key: "nope") }
    }

    @Test("the client keeps no cache of its own: den-edge's max-age, in the HTTP cache beneath, decides")
    func test_ratings_noOwnCache() async throws {
        let mock = MockHTTPClient().on("/ratings/", .ok(try Fixtures.data("omdb/omdb_fightclub.json")))
        let c = client(mock)
        _ = try await c.ratings(for: fightClub)
        _ = try await c.ratings(for: fightClub)
        #expect(mock.requestCount == 2)
    }

    @Test("a known-absent title's 404 is kept for its max-age; a no-store not_cached 404 is asked again")
    func test_ratings_absentKeptOnlyWhenDeclared() async throws {
        func cached(_ mock: MockHTTPClient) -> RatingsClient {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("den-ratings-\(UUID().uuidString)")
            return RatingsClient(httpClient: CachingHTTPClient(wrapping: mock, store: DiskCacheStore(directory: dir), ttl: 86_400),
                                 baseURL: edge)
        }
        let absent = MockHTTPClient().on("/ratings/", MockHTTPClient.Stub.status(404, body: Data(#"{"error":"not_found"}"#.utf8))
            .with(headers: ["Cache-Control": "public, max-age=3600"]))
        let known = cached(absent)
        for _ in 0..<2 { await #expect(throws: RatingsError.notFound) { _ = try await known.ratings(for: fightClub) } }
        #expect(absent.requestCount == 1)

        let notCached = MockHTTPClient().on("/ratings/", MockHTTPClient.Stub.status(404, body: Data(#"{"error":"not_cached"}"#.utf8))
            .with(headers: ["Cache-Control": "no-store"]))
        let unknown = cached(notCached)
        for _ in 0..<2 { await #expect(throws: RatingsError.notFound) { _ = try await unknown.ratings(for: fightClub) } }
        #expect(notCached.requestCount == 2)
    }
}
