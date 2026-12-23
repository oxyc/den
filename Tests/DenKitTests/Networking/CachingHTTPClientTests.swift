import Foundation
import Synchronization
import Testing
@testable import DenKit

/// Parks every request until `release()` so concurrent callers really overlap, and counts how many reached
/// it. Answers `no-store` by default, so the disk cache can't hide a second fetch: a caller that missed the
/// shared flight would re-fetch and show up in `hits`.
final class GatedHTTPClient: HTTPClient, @unchecked Sendable {
    private struct State {
        var hits = 0
        var open = false
        var parked: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())
    private let headers: [String: String]
    private let body: Data

    init(headers: [String: String] = ["Cache-Control": "no-store"], body: Data = Data("body".utf8)) {
        self.headers = headers
        self.body = body
    }

    var hits: Int { state.withLock { $0.hits } }

    func release() {
        let parked = state.withLock { s in
            s.open = true
            defer { s.parked = [] }
            return s.parked
        }
        parked.forEach { $0.resume() }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await withCheckedContinuation { continuation in
            let proceed = state.withLock { s -> Bool in
                s.hits += 1
                if s.open { return true }
                s.parked.append(continuation)
                return false
            }
            if proceed { continuation.resume() }
        }
        try Task.checkCancellation()   // a fetch cancelled along with one of its waiters fails here
        return (body,
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
    }
}

@Suite("DiskCacheStore + CachingHTTPClient (reusable persistent cache)")
struct CachingHTTPClientTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("den-cache-\(UUID().uuidString)")
    }

    @Test("disk store: store + retrieve; expires after TTL")
    func test_diskStore() async {
        let clock = TestTimeSource()
        let store = DiskCacheStore(directory: tempDir(), time: clock)
        await store.store(Data("hello".utf8), for: "k", ttl: 100)
        #expect(await store.value(for: "k") == Data("hello".utf8))
        clock.advance(by: 101)
        #expect(await store.value(for: "k") == nil)
    }

    @Test("a GET is cached → the second call serves from disk (no second request)")
    func test_cachingGET() async throws {
        let mock = MockHTTPClient().on("/movie/550", .ok(Data(#"{"id":550}"#.utf8)))
        let client = CachingHTTPClient(wrapping: mock, store: DiskCacheStore(directory: tempDir()), ttl: 86_400)
        let request = URLRequest(url: URL(string: "https://api.themoviedb.org/3/movie/550?api_key=x")!)
        let (first, _) = try await client.data(for: request)
        let (second, _) = try await client.data(for: request)
        #expect(first == second)
        #expect(mock.requestCount == 1)
    }

    @Test("persists across instances (survives a relaunch)")
    func test_persists() async throws {
        let dir = tempDir()
        let request = URLRequest(url: URL(string: "https://api.example/x?api_key=secret")!)
        _ = try await CachingHTTPClient(wrapping: MockHTTPClient().on("/x", .ok(Data("v1".utf8))),
                                        store: DiskCacheStore(directory: dir), ttl: 86_400).data(for: request)
        // A new store + client over the same dir = a relaunch; the cached value persists.
        let mock2 = MockHTTPClient().on("/x", .ok(Data("v2".utf8)))
        let (data, _) = try await CachingHTTPClient(wrapping: mock2, store: DiskCacheStore(directory: dir), ttl: 86_400)
            .data(for: request)
        #expect(data == Data("v1".utf8))
        #expect(mock2.requestCount == 0)
    }

    @Test("a reload request skips the stored copy, and its answer replaces it")
    func test_reloadSkipsAndReplaces() async throws {
        let dir = tempDir()
        let request = URLRequest(url: URL(string: "https://addon.example/manifest.json")!)
        _ = try await CachingHTTPClient(wrapping: MockHTTPClient().on("/manifest.json", .ok(Data("v1".utf8))),
                                        store: DiskCacheStore(directory: dir), ttl: 86_400).data(for: request)
        let updated = MockHTTPClient().on("/manifest.json", .ok(Data("v2".utf8)))
        let client = CachingHTTPClient(wrapping: updated, store: DiskCacheStore(directory: dir), ttl: 86_400)
        #expect(try await client.data(for: request).0 == Data("v1".utf8), "a plain GET still gets the stored copy")
        var reload = request
        reload.cachePolicy = .reloadIgnoringLocalCacheData
        #expect(try await client.data(for: reload).0 == Data("v2".utf8))
        #expect(try await client.data(for: request).0 == Data("v2".utf8), "the fresh answer was stored")
        #expect(updated.requestCount == 1)
    }

    @Test("non-GET bypasses the cache")
    func test_postBypasses() async throws {
        let mock = MockHTTPClient().on("/p", .ok(Data("ok".utf8)))
        let client = CachingHTTPClient(wrapping: mock, store: DiskCacheStore(directory: tempDir()), ttl: 86_400)
        var request = URLRequest(url: URL(string: "https://api.example/p")!)
        request.httpMethod = "POST"
        _ = try await client.data(for: request)
        _ = try await client.data(for: request)
        #expect(mock.requestCount == 2)
    }

    /// A fake that returns a fixed 200 with the given headers, and records `If-None-Match`.
    final class HeaderFake: HTTPClient, @unchecked Sendable {
        let url: URL
        let headers: [String: String]
        nonisolated(unsafe) private(set) var ifNoneMatch: String?
        init(url: URL, headers: [String: String]) { self.url = url; self.headers = headers }
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            return (Data("body".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }
    }

    @Test("Cache-Control: max-age drives the TTL, overriding the per-URL fallback")
    func test_maxAgeDrivesTTL() async throws {
        let clock = TestTimeSource()
        let url = URL(string: "https://reel/meta/x.json")!
        let store = DiskCacheStore(directory: tempDir(), time: clock)
        // Fallback TTL is huge; the response says max-age=100 → the header must win.
        let client = CachingHTTPClient(wrapping: HeaderFake(url: url, headers: ["Cache-Control": "public, max-age=100"]),
                                       store: store, ttl: 999_999)
        _ = try await client.data(for: URLRequest(url: url))
        #expect(await store.entry(for: url.absoluteString)?.isFresh == true)
        clock.advance(by: 101)   // past the header's max-age, but far short of the 999,999 fallback
        #expect(await store.entry(for: url.absoluteString)?.isFresh == false)
    }

    @Test("ETag / Last-Modified are captured and persisted for a conditional revalidation")
    func test_persistsValidators() async throws {
        let clock = TestTimeSource()
        let url = URL(string: "https://reel/meta/y.json")!
        let store = DiskCacheStore(directory: tempDir(), time: clock)
        let client = CachingHTTPClient(wrapping: HeaderFake(url: url, headers: [
            "Cache-Control": "max-age=100", "ETag": "\"abc\"", "Last-Modified": "Mon, 01 Jan 2035 00:00:00 GMT"]),
                                       store: store, ttl: 100)
        _ = try await client.data(for: URLRequest(url: url))
        let entry = await store.entry(for: url.absoluteString)
        #expect(entry?.etag == "\"abc\"")
        #expect(entry?.lastModified == "Mon, 01 Jan 2035 00:00:00 GMT")
    }

    @Test("maxAge parses the directive list, case-insensitively; nil when absent")
    func test_maxAgeParsing() {
        let url = URL(string: "https://x")!
        func cc(_ v: String?) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: v.map { ["Cache-Control": $0] })!
        }
        #expect(CachingHTTPClient.maxAge(cc("public, max-age=604800")) == 604800)
        #expect(CachingHTTPClient.maxAge(cc("MAX-AGE=42")) == 42)
        #expect(CachingHTTPClient.maxAge(cc("public")) == nil)
        #expect(CachingHTTPClient.maxAge(cc(nil)) == nil)
        // L4: tolerate whitespace around `=` and surrounding quotes on the value.
        #expect(CachingHTTPClient.maxAge(cc("public, max-age= 100")) == 100)
        #expect(CachingHTTPClient.maxAge(cc("max-age = 100")) == 100)
        #expect(CachingHTTPClient.maxAge(cc("max-age=\"100\"")) == 100)
        #expect(CachingHTTPClient.maxAge(cc("max-age=-5")) == 0)          // clamped, immediately stale
        #expect(CachingHTTPClient.maxAge(cc("no-store")) == nil)
    }

    @Test("boundedData caches like data(for:) and delegates the cold-miss to the bounded fetch (H1)")
    func test_boundedDataCaches() async throws {
        let mock = MockHTTPClient().on("/c", .ok(Data("rows".utf8)))
        let client = CachingHTTPClient(wrapping: mock, store: DiskCacheStore(directory: tempDir()), ttl: 86_400)
        let request = URLRequest(url: URL(string: "https://atlas/catalog/c")!)
        let (first, _) = try await client.boundedData(for: request, maxBytes: 1_000)
        let (second, _) = try await client.boundedData(for: request, maxBytes: 1_000)   // served from disk
        #expect(first == second)
        #expect(mock.requestCount == 1)   // only the cold miss hit the wrapped (bounded) client
    }

    @Test("no-store is never persisted; no-cache is (to revalidate each use); a 404 only with an explicit max-age")
    func test_respectsNoStore() {
        let url = URL(string: "https://reel/meta/movie/tt7144666.json")!
        func response(_ cacheControl: String?, status: Int = 200) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                            headerFields: cacheControl.map { ["Cache-Control": $0] })!
        }
        #expect(CachingHTTPClient.isStorable(response("public, max-age=604800")))  // a real trailer → cache
        #expect(CachingHTTPClient.isStorable(response(nil)))                        // no header → cache (default)
        #expect(!CachingHTTPClient.isStorable(response("no-store")))                // empty /meta → don't cache
        #expect(CachingHTTPClient.isStorable(response("no-cache")))                 // kept, but never fresh
        #expect(!CachingHTTPClient.isStorable(response(nil, status: 404)))          // absence not declared stable
        #expect(CachingHTTPClient.isStorable(response("public, max-age=3600", status: 404)))   // known-absent title
        #expect(!CachingHTTPClient.isStorable(response("no-store, max-age=3600", status: 404)))
        #expect(!CachingHTTPClient.isStorable(response(nil, status: 500)))
    }

    /// Poll until `condition` holds (bounded, ~2 s) — for waiting on a request to reach a gated client.
    private func waitUntil(_ condition: () -> Bool) async {
        var tries = 0
        while !condition(), tries < 1_000 {
            tries += 1
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test("identical concurrent cold GETs share one fetch")
    func test_concurrentMissesShareOneFetch() async throws {
        let gate = GatedHTTPClient()
        let client = CachingHTTPClient(wrapping: gate, store: DiskCacheStore(directory: tempDir()), ttl: 86_400)
        let request = URLRequest(url: URL(string: "https://api.example/genres")!)
        async let first = client.data(for: request)
        async let second = client.data(for: request)
        await waitUntil { gate.hits >= 1 }
        try await Task.sleep(for: .milliseconds(50))   // time for the second caller to join the flight
        gate.release()
        let (a, b) = try await (first, second)
        #expect(a.0 == b.0)
        #expect(gate.hits == 1)
    }

    @Test("a capped fetch never shares with an uncapped one")
    func test_cappedAndUncappedDontShare() async throws {
        let gate = GatedHTTPClient()
        let client = CachingHTTPClient(wrapping: gate, store: DiskCacheStore(directory: tempDir()), ttl: 86_400)
        let request = URLRequest(url: URL(string: "https://atlas/catalog/c")!)
        async let uncapped = client.data(for: request)
        async let capped = client.boundedData(for: request, maxBytes: 1_000)
        await waitUntil { gate.hits >= 2 }             // both reached the network while neither had settled
        gate.release()
        _ = try await (uncapped, capped)
        #expect(gate.hits == 2)
    }

    @Test("a failed fetch isn't kept: the next call fetches again")
    func test_failureNotShared() async throws {
        let mock = MockHTTPClient().onSequence("/x", [.failure(URLError(.timedOut)), .ok(Data("v".utf8))])
        let client = CachingHTTPClient(wrapping: mock, store: DiskCacheStore(directory: tempDir()), ttl: 86_400)
        let request = URLRequest(url: URL(string: "https://api.example/x")!)
        await #expect(throws: URLError.self) { try await client.data(for: request) }
        let (data, _) = try await client.data(for: request)
        #expect(data == Data("v".utf8))
        #expect(mock.requestCount == 2)
    }

    @Test("one waiter cancelling doesn't cancel the fetch for the other")
    func test_cancelledWaiterDoesNotFailOthers() async throws {
        let gate = GatedHTTPClient()
        let client = CachingHTTPClient(wrapping: gate, store: DiskCacheStore(directory: tempDir()), ttl: 86_400)
        let request = URLRequest(url: URL(string: "https://api.example/genres")!)
        let quitter = Task { try await client.data(for: request) }
        let stayer = Task { try await client.data(for: request) }
        await waitUntil { gate.hits >= 1 }
        try await Task.sleep(for: .milliseconds(50))
        quitter.cancel()
        gate.release()
        let (data, _) = try await stayer.value
        #expect(data == Data("body".utf8))
        await #expect(throws: CancellationError.self) { try await quitter.value }   // not a stale result
        #expect(gate.hits == 1)
    }

    @Test("a key/token in the URL never lands on disk as plaintext (hashed filename)")
    func test_noPlaintextSecret() async throws {
        let dir = tempDir()
        let request = URLRequest(url: URL(string: "https://api.example/x?api_key=SUPERSECRET")!)
        _ = try await CachingHTTPClient(wrapping: MockHTTPClient().on("/x", .ok(Data("body".utf8))),
                                        store: DiskCacheStore(directory: dir), ttl: 86_400).data(for: request)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        #expect(!files.isEmpty)
        #expect(files.allSatisfy { !$0.lastPathComponent.contains("SUPERSECRET") })
    }
}
