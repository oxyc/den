import Foundation
import Testing
@testable import DenKit

/// How long a stored response may be used, and for what: the origin's `max-age` less `Age`, its
/// `stale-while-revalidate` and `stale-if-error` windows, `must-revalidate` and `no-cache`, the bounded defaults
/// for a response that names none, and what a hit replays. Every case runs on an injected clock.
@Suite("cache freshness + stale windows", .serialized)
struct CacheFreshnessTests {
    private let url = URL(string: "https://edge.example/tmdb/3/movie/550")!
    private var request: URLRequest { URLRequest(url: url) }

    private struct Rig {
        let client: CachingHTTPClient
        let mock: MockHTTPClient
        let store: DiskCacheStore
        let clock: TestTimeSource
    }

    /// A client whose origin answers `stubs` in turn (the last repeats), with `ttl` as the fallback TTL.
    private func rig(_ stubs: [MockHTTPClient.Stub], ttl: TimeInterval = 100) -> Rig {
        let clock = TestTimeSource()
        let store = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("den-fresh-\(UUID().uuidString)"), time: clock)
        let mock = MockHTTPClient().onSequence("movie/550", stubs)
        return Rig(client: CachingHTTPClient(wrapping: mock, store: store, ttl: ttl), mock: mock, store: store, clock: clock)
    }

    private func ok(_ body: String, _ cacheControl: String? = nil, _ extra: [String: String] = [:]) -> MockHTTPClient.Stub {
        var headers = extra
        headers["Cache-Control"] = cacheControl
        return MockHTTPClient.Stub.ok(Data(body.utf8)).with(headers: headers)
    }

    private func body(_ rig: Rig) async throws -> String {
        String(decoding: try await rig.client.data(for: request).0, as: UTF8.self)
    }

    private func settle(_ rig: Rig, until predicate: @escaping @Sendable (DiskCacheStore.Cached?) -> Bool) async {
        for _ in 0..<200 {
            if predicate(await rig.store.entry(for: url.absoluteString)) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the background revalidation never settled")
    }

    @Test("inside stale-while-revalidate: the stale body at once, the new one stored in the background")
    func test_insideStaleWhileRevalidate() async throws {
        let r = rig([ok("v1", "max-age=10, stale-while-revalidate=100"), ok("v2", "max-age=10, stale-while-revalidate=100")])
        #expect(try await body(r) == "v1")
        r.clock.advance(by: 50)
        #expect(try await body(r) == "v1")
        await settle(r) { $0?.data == Data("v2".utf8) }
    }

    @Test("past stale-while-revalidate: a miss, answered by the origin before returning")
    func test_pastStaleWhileRevalidate() async throws {
        let r = rig([ok("v1", "max-age=10, stale-while-revalidate=100"), ok("v2", "max-age=10")])
        _ = try await body(r)
        r.clock.advance(by: 200)
        #expect(try await body(r) == "v2")
        #expect(r.mock.requestCount == 2)
    }

    @Test("past stale-while-revalidate, a failing origin is covered by stale-if-error, and backs off")
    func test_staleIfErrorCoversFailure() async throws {
        for failure in [MockHTTPClient.Stub.status(503), .status(429), .failure(URLError(.timedOut))] {
            let r = rig([ok("v1", "max-age=10, stale-while-revalidate=10, stale-if-error=1000"), failure])
            _ = try await body(r)
            r.clock.advance(by: 100)
            let (data, response) = try await r.client.data(for: request)
            #expect(data == Data("v1".utf8))
            #expect(response.statusCode == 200)
            let asked = r.mock.requestCount
            _ = try await body(r)
            #expect(r.mock.requestCount == asked, "a failing origin is asked at most once a minute")
        }
    }

    @Test("past stale-if-error, the origin's failure reaches the caller")
    func test_pastStaleIfError() async throws {
        let failing = rig([ok("v1", "max-age=10, stale-while-revalidate=10, stale-if-error=100"), .status(503)])
        _ = try await body(failing)
        failing.clock.advance(by: 500)
        #expect(try await failing.client.data(for: request).1.statusCode == 503)

        let down = rig([ok("v1", "max-age=10, stale-if-error=100"), .failure(URLError(.timedOut))])
        _ = try await body(down)
        down.clock.advance(by: 500)
        await #expect(throws: URLError.self) { _ = try await down.client.data(for: request) }
    }

    @Test("must-revalidate: never served stale, not even for a failing origin")
    func test_mustRevalidate() async throws {
        let r = rig([ok("v1", "max-age=10, must-revalidate"), .failure(URLError(.timedOut))])
        #expect(try await body(r) == "v1")
        r.clock.advance(by: 11)
        await #expect(throws: URLError.self) { _ = try await r.client.data(for: request) }
    }

    @Test("no-cache: stored, and every use is a conditional request answered by a 304")
    func test_noCacheRevalidatesEachUse() async throws {
        let r = rig([ok("v1", "no-cache", ["ETag": "\"e1\""]), .status(304)])
        #expect(try await body(r) == "v1")
        let (data, response) = try await r.client.data(for: request)
        #expect(data == Data("v1".utf8), "a 304 is answered with the stored body")
        #expect(response.statusCode == 200)
        #expect(r.mock.requestCount == 2)
        #expect(r.mock.lastRequest?.value(forHTTPHeaderField: "If-None-Match") == "\"e1\"")
    }

    @Test("origin-only mode invents no lifetime and revalidates a headerless response by ETag")
    func test_originOnlyRevalidatesHeaderlessResponse() async throws {
        let clock = TestTimeSource()
        let store = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("den-origin-cache-\(UUID().uuidString)"), time: clock)
        let mock = MockHTTPClient().onSequence("movie/550", [
            ok("v1", nil, ["ETag": "\"e1\""]), .status(304)
        ])
        let client = CachingHTTPClient(
            wrapping: mock, store: store, ttl: 999_999, trustsOriginOnly: true
        )

        #expect(String(decoding: try await client.data(for: request).0, as: UTF8.self) == "v1")
        #expect(String(decoding: try await client.data(for: request).0, as: UTF8.self) == "v1")
        #expect(mock.requestCount == 2)
        #expect(mock.lastRequest?.value(forHTTPHeaderField: "If-None-Match") == "\"e1\"")
    }

    @Test("Age is subtracted from max-age")
    func test_ageShortensFreshness() async throws {
        let r = rig([ok("v1", "max-age=100", ["Age": "90"])])
        _ = try await body(r)
        #expect(await r.store.entry(for: url.absoluteString)?.isFresh == true)
        r.clock.advance(by: 11)
        #expect(await r.store.entry(for: url.absoluteString)?.isFresh == false)
    }

    @Test("origin-only mode keeps a six-month response for the full declared lifetime")
    func test_originOnlyHonorsLongMaxAgeExactly() async throws {
        let clock = TestTimeSource()
        let store = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("den-long-cache-\(UUID().uuidString)"), time: clock)
        let mock = MockHTTPClient().onSequence("movie/550", [
            ok("v1", "public, max-age=15552000"), ok("v2", "public, max-age=15552000")
        ])
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 0, trustsOriginOnly: true)

        #expect(String(decoding: try await client.data(for: request).0, as: UTF8.self) == "v1")
        clock.advance(by: 15_551_999)
        #expect(String(decoding: try await client.data(for: request).0, as: UTF8.self) == "v1")
        #expect(mock.requestCount == 1)
        clock.advance(by: 2)
        #expect(String(decoding: try await client.data(for: request).0, as: UTF8.self) == "v2")
        #expect(mock.requestCount == 2)
    }

    @Test("a hit replays the stored status and headers, not a bare 200")
    func test_hitReplaysHeaders() async throws {
        let r = rig([ok("v1", "max-age=100", ["ETag": "\"e1\"", "Last-Modified": "Wed, 21 Oct 2015 07:28:00 GMT",
                                             "X-Den-Degraded": "stale_catalog", "Set-Cookie": "a=b"])])
        _ = try await body(r)
        let (_, hit) = try await r.client.data(for: request)
        #expect(r.mock.requestCount == 1)
        #expect(hit.statusCode == 200)
        #expect(hit.value(forHTTPHeaderField: "ETag") == "\"e1\"")
        #expect(hit.value(forHTTPHeaderField: "Last-Modified") == "Wed, 21 Oct 2015 07:28:00 GMT")
        #expect(hit.value(forHTTPHeaderField: "Cache-Control") == "max-age=100")
        #expect(hit.value(forHTTPHeaderField: "X-Den-Degraded") == "stale_catalog")
        #expect(hit.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(hit.value(forHTTPHeaderField: "Set-Cookie") == nil)
    }

    @Test("a 404 with an explicit max-age is kept and replayed as a 404; one without is asked again")
    func test_declared404Kept() async throws {
        let kept = rig([MockHTTPClient.Stub.status(404).with(headers: ["Cache-Control": "public, max-age=3600"])])
        #expect(try await kept.client.data(for: request).1.statusCode == 404)
        #expect(try await kept.client.data(for: request).1.statusCode == 404)
        #expect(kept.mock.requestCount == 1)

        let bare = rig([.status(404)])
        _ = try await bare.client.data(for: request)
        _ = try await bare.client.data(for: request)
        #expect(bare.mock.requestCount == 2)
    }

    @Test("no stale windows named: served while revalidating for one more fallback TTL, then a miss")
    func test_defaultStaleWhileRevalidate() async throws {
        let inside = rig([ok("v1"), ok("v2")], ttl: 100)
        _ = try await body(inside)
        inside.clock.advance(by: 150)
        #expect(try await body(inside) == "v1")
        await settle(inside) { $0?.data == Data("v2".utf8) }

        let past = rig([ok("v1"), ok("v2")], ttl: 100)
        _ = try await body(past)
        past.clock.advance(by: 250)
        #expect(try await body(past) == "v2")
    }

    @Test("no stale windows named: a failing origin is covered for a week, not for ever")
    func test_defaultStaleIfError() async throws {
        let r = rig([ok("v1"), .status(503)], ttl: 100)
        _ = try await body(r)
        r.clock.advance(by: .days(6))
        #expect(try await body(r) == "v1")
        r.clock.advance(by: .days(2))
        #expect(try await r.client.data(for: request).1.statusCode == 503)
    }
}
