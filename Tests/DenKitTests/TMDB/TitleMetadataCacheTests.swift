import CryptoKit
import Foundation
import Testing
@testable import DenKit

@Suite("Shared title metadata")
struct TitleMetadataCacheTests {
    private let base = URL(string: "https://edge.test")!

    @Test("a second client reuses validated fields without TMDB detail")
    func reuse() async throws {
        let observedAt = UInt64(Date().timeIntervalSince1970 * 1_000)
        let answer = Data(#"""
        {"entries":[{"type":"movie","id":550,"source":"tmdb","fields":{
          "rating":{"value":8.4,"observedAt":\#(observedAt)},"voteCount":{"value":100,"observedAt":\#(observedAt)},
          "posterPath":{"value":"/f.jpg","observedAt":\#(observedAt)}
        }}]}
        """#.utf8)
        let http = MockHTTPClient().on("metadata/title/query", .ok(answer))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base)
        let metadata = await cache.metadata(for: MediaIdentifier(id: TMDBID(rawValue: 550), mediaType: .movie))
        #expect(metadata == .init(rating: 8.4, ratingSource: .tmdb, voteCount: 100, posterPath: "/f.jpg"))
        #expect(http.requestCount == 1)
        #expect(http.requestedURLs.allSatisfy { !$0.contains("api.themoviedb.org") })
    }

    @Test("a batch naming the same title twice answers it once instead of trapping")
    func duplicateIdentifiers() async {
        let observedAt = UInt64(Date().timeIntervalSince1970 * 1_000)
        let answer = Data(#"""
        {"entries":[{"type":"movie","id":550,"source":"tmdb","fields":{
          "posterPath":{"value":"/f.jpg","observedAt":\#(observedAt)}}}]}
        """#.utf8)
        let http = MockHTTPClient().on("metadata/title/query", .ok(answer))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base)
        let id = MediaIdentifier(550, .movie)
        let metadata = await cache.metadata(for: [id, MediaIdentifier(551, .movie), id])
        #expect(metadata.count == 1)
        #expect(metadata[id]?.posterPath == "/f.jpg")
    }

    @Test("a failed shared-metadata lookup backs off before retrying")
    func failedLookupBackoff() async {
        let clock = TestClock(1_000_000)
        let http = MockHTTPClient().onSequence("metadata/title/query", [
            .status(503), .json(#"{"entries":[]}"#),
        ])
        let cache = TitleMetadataCacheClient(
            httpClient: http, baseURL: base, now: clock.read
        )
        let id = MediaIdentifier(550, .movie)
        _ = await cache.metadata(for: id)
        _ = await cache.metadata(for: id)
        #expect(http.requestCount == 1, "adjacent rows must not immediately retry a failed shared lookup")
        clock.advance(by: 29_999)
        _ = await cache.metadata(for: id)
        #expect(http.requestCount == 1)
        clock.advance(by: 1)
        _ = await cache.metadata(for: id)
        #expect(http.requestCount == 2)
    }

    @Test("adjacent Atlas rows share one metadata query")
    func adjacentRowsBatch() async {
        let http = MockHTTPClient().on("metadata/title/query", .json(#"{"entries":[]}"#))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base)
        async let first = cache.metadata(for: (1...8).map { MediaIdentifier($0, .movie) })
        async let second = cache.metadata(for: (101...108).map { MediaIdentifier($0, .movie) })
        _ = await (first, second)
        #expect(http.requestCount == 1, "row-local callers should rendezvous into one batch")
        let body = String(decoding: http.lastRequest?.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains(#""id":1"#) && body.contains(#""id":108"#))
    }

    /// Home's fresh rows ask for ~1,500 titles at once: 15 queries of 100 sent one after another were 15 round trips.
    @Test("a large lookup asks at den-edge's 200-title limit, a few queries at once, and answers every title")
    func largeLookupBatchesAtTheLimit() async {
        let edge = MetadataQueryEdge(latency: .milliseconds(20))
        let cache = TitleMetadataCacheClient(httpClient: edge, baseURL: base)
        let ids = (1...1_500).map { MediaIdentifier($0, .movie) }
        let metadata = await cache.metadata(for: ids)
        #expect(metadata.count == 1_500)
        #expect(metadata[MediaIdentifier(1_234, .movie)]?.posterPath == "/1234.jpg")
        let sizes = edge.querySizes
        #expect(sizes.count == 8, "1,500 titles are eight queries of at most 200: \(sizes)")
        #expect(sizes.allSatisfy { $0 <= 200 })
        #expect(edge.mostInFlight > 1, "the queries overlap rather than wait for one another")
        #expect(edge.mostInFlight <= 4, "a bounded few at once: \(edge.mostInFlight)")
    }

    /// The fresh-rows lookup under the latency of a slow link: 50 ms per request on the TV's LAN, 150 ms on a phone.
    @Test("benchmark: 1,500-title metadata lookup under latency", .enabled(if: latencyBench), arguments: [50, 150])
    func largeLookupUnderLatency(latencyMS: Int) async {
        var runs: [Int] = []
        var queries = 0
        for _ in 0..<5 {
            let edge = MetadataQueryEdge(latency: .milliseconds(latencyMS))
            let cache = TitleMetadataCacheClient(httpClient: edge, baseURL: base)
            let ids = (1...1_500).map { MediaIdentifier($0, .movie) }
            let started = ContinuousClock.now
            _ = await cache.metadata(for: ids)
            runs.append(Perf.since(started))
            queries = edge.querySizes.count
        }
        print("BENCH metadata lookup 1500 ids @ \(latencyMS) ms: median \(runs.sorted()[runs.count / 2]) ms "
              + "(runs \(runs)), \(queries) queries")
    }

    @Test("future and expired field timestamps are ignored independently")
    func timestamps() async {
        let now = UInt64(Date().timeIntervalSince1970 * 1_000)
        let expired = now - 181 * 86_400_000
        let answer = Data(#"""
        {"entries":[{"type":"movie","id":550,"source":"tmdb","fields":{
          "rating":{"value":8.4,"observedAt":\#(now + 60_000)},
          "voteCount":{"value":100,"observedAt":\#(expired)},
          "posterPath":{"value":"/f.jpg","observedAt":\#(now)}
        }}]}
        """#.utf8)
        let http = MockHTTPClient().on("metadata/title/query", .ok(answer))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base)
        let metadata = await cache.metadata(for: MediaIdentifier(550, .movie))
        #expect(metadata == .init(rating: nil, ratingSource: nil, voteCount: nil, posterPath: "/f.jpg"))
    }

    @Test("rating sources remain distinct and the newest valid observation is reused")
    func sources() async throws {
        let now = UInt64(Date().timeIntervalSince1970 * 1_000)
        let answer = Data(#"""
        {"entries":[
          {"type":"movie","id":550,"source":"tmdb","fields":{
            "rating":{"value":8.4,"observedAt":\#(now - 1)}}},
          {"type":"movie","id":550,"source":"justwatch-imdb","fields":{
            "rating":{"value":7.4,"observedAt":\#(now)}}}
        ]}
        """#.utf8)
        let http = MockHTTPClient().on("metadata/title/query", .ok(answer))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base)
        let metadata = try #require(await cache.metadata(for: MediaIdentifier(550, .movie)))
        #expect(metadata.rating == 7.4)
        #expect(metadata.ratingSource == .justWatchIMDb)
    }

    @Test("direct TMDB values are published with membership and allowlisted fields")
    func publish() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let http = MockHTTPClient().on("metadata/title", .status(204))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base, member: { keys })
        let answer = Data(#"""
        {"results":[{"id":550,"vote_average":8.4,"vote_count":100,
          "poster_path":"/f.jpg","overview":"ignored"}]}
        """#.utf8)
        await cache.observeTMDB(path: "/trending/movie/day", data: answer)
        let request = try #require(http.lastRequest)
        #expect(request.httpMethod == "PUT")
        #expect(request.value(forHTTPHeaderField: "x-den-library-member") == "\(keys.id):\(keys.member)")
        let body = String(data: try #require(request.httpBody), encoding: .utf8)
        #expect(body?.contains("posterPath") == true)
        #expect(body?.contains(#""source":"tmdb""#) == true)
        #expect(body?.contains("overview") == false)
    }

    @Test("a rate-limited publish does not hold the host for every other request to it")
    func rateLimitedPublishLeavesHostOpen() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let mock = MockHTTPClient()
            .on("metadata/title", .status(429).with(headers: ["Retry-After": "30"]))
            .setFallback(.ok(Data("{}".utf8)))
        let http = ResilientHTTPClient(wrapping: mock, policy: RetryPolicy(maxAttempts: 3),
                                       time: TestTimeSource(), sleep: { _ in }, jitter: { 1 })
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base, member: { keys })
        let answer = Data(#"{"results":[{"id":550,"vote_average":8.4,"vote_count":100,"poster_path":"/f.jpg"}]}"#.utf8)

        await cache.observeTMDB(path: "/trending/movie/day", data: answer)

        #expect(mock.requestedURLs.contains { $0.hasSuffix("/metadata/title") }, "the publish must reach den-edge")
        #expect(await http.breakerState(host: "edge.test") == .closed)
        let (_, other) = try await http.data(for: URLRequest(url: base.appendingPathComponent("tmdb/tv/1")))
        #expect(other.statusCode == 200, "the key probes and the library pull ride the same host")
    }

    @Test("Atlas IMDb ratings publish with JustWatch provenance")
    func atlasPublishes() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 8, count: 32)))
        let http = MockHTTPClient().on("metadata/title", .status(204))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base, member: { keys })
        let item = AddonCatalogItem(moviedbID: 550, imdbID: "tt0137523", type: .movie,
                                    name: "Fight Club", posterURL: nil, year: 1999,
                                    imdbRating: 7.4, popularity: 1)
        await cache.observeAtlas([item])
        let body = String(data: try #require(http.lastRequest?.httpBody), encoding: .utf8)
        #expect(body?.contains(#""source":"justwatch-imdb""#) == true)
        #expect(body?.contains(#""rating":7.4"#) == true)
    }

    @Test("successful publication dedupe expires before server retention")
    func publicationRefreshes() async {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))
        let http = MockHTTPClient().on("metadata/title", .status(204))
        let clock = TestClock(1_000_000)
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: base, member: { keys }, now: clock.read)
        let answer = Data(#"{"id":550,"vote_average":8.4}"#.utf8)
        await cache.observeTMDB(path: "/movie/550", data: answer)
        await cache.observeTMDB(path: "/movie/550", data: answer)
        #expect(http.requestCount == 1)
        clock.advance(by: 90 * 86_400_000)
        await cache.observeTMDB(path: "/movie/550", data: answer)
        #expect(http.requestCount == 2)
    }

    /// den-edge records what its TMDB proxy fetches, so an answer through it is not sent back; one the TV asked TMDB
    /// for with its own key, after den-edge failed, never passed through den-edge and is.
    @Test("TMDBClient publishes only what it fetched from TMDB directly")
    func clientPublishesOnlyDirectAnswers() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 3, count: 32)))
        func page(_ id: Int) -> Data {
            Data(#"{"page":1,"total_pages":1,"results":[{"id":\#(id),"title":"T","name":"T","vote_average":8.4,"vote_count":100}]}"#.utf8)
        }
        let http = MockHTTPClient()
            .on("edge.test/tmdb/3/trending/tv", .status(503))
            .on("edge.test/tmdb", .ok(page(550)))
            .on("api.themoviedb.org", .ok(page(1399)))
            .on("metadata.test", .status(204))
        let cache = TitleMetadataCacheClient(httpClient: http, baseURL: URL(string: "https://metadata.test")!, member: { keys })
        let client = TMDBClient(httpClient: http, apiKey: { "own" }, edge: URL(string: "https://edge.test/tmdb/3")!,
                                member: { keys }, metadataCache: cache)
        #expect(try await client.trending(.movie).items.first?.voteAverage == 8.4, "through den-edge")
        #expect(try await client.trending(.tv).items.first?.tmdbID.rawValue == 1399, "from TMDB, den-edge down")
        for _ in 0..<50 where !http.requestedURLs.contains(where: { $0.contains("metadata.test/metadata/title") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        let writes = http.allRequests.filter { $0.url?.host == "metadata.test" }
        #expect(writes.map(\.httpMethod) == ["PUT"])
        let body = String(decoding: try #require(writes.first?.httpBody), as: UTF8.self)
        #expect(body.contains(#""id":1399"#) && !body.contains(#""id":550"#))
    }
}

/// Benchmarks under injected latency run only when asked: `DEN_LATENCY_BENCH=1`.
private let latencyBench = ProcessInfo.processInfo.environment["DEN_LATENCY_BENCH"] == "1"

/// den-edge's `/metadata/title/query`, answering every title it is asked for with a poster, after `latency`.
/// Records each query's size and how many were in flight at once.
private final class MetadataQueryEdge: HTTPClient, @unchecked Sendable {
    private struct Query: Decodable { struct Ref: Decodable { let type: String; let id: Int }; let titles: [Ref] }
    private let lock = NSLock()
    private let latency: Duration
    private var sizes: [Int] = []
    private var inFlight = 0
    private var most = 0

    init(latency: Duration) { self.latency = latency }

    var querySizes: [Int] { lock.withLock { sizes } }
    var mostInFlight: Int { lock.withLock { most } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let query = try JSONDecoder().decode(Query.self, from: request.httpBody ?? Data())
        lock.withLock {
            sizes.append(query.titles.count)
            inFlight += 1
            most = max(most, inFlight)
        }
        defer { lock.withLock { inFlight -= 1 } }
        try await Task.sleep(for: latency)
        let observedAt = UInt64(Date().timeIntervalSince1970 * 1_000)
        let entries = query.titles.map {
            #"{"type":"\#($0.type)","id":\#($0.id),"source":"tmdb","fields":{"posterPath":{"value":"/\#($0.id).jpg","observedAt":\#(observedAt)}}}"#
        }
        let body = Data(#"{"entries":[\#(entries.joined(separator: ","))]}"#.utf8)
        return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64

    init(_ value: UInt64) { self.value = value }

    func read() -> UInt64 {
        lock.withLock { value }
    }

    func advance(by interval: UInt64) {
        lock.withLock { value += interval }
    }
}
