import Foundation
import Testing
@testable import DenKit

/// Stale-while-revalidate is the half of the cache that runs AFTER the caller has its answer: the stale
/// body goes out instantly and a conditional GET decides, in the background, whether to keep it, replace
/// it, or back off. None of it was covered — and every branch either serves the viewer stale data or
/// hammers an origin that is already failing.
@Suite("conditional revalidation + stale-if-error", .serialized)
struct RevalidationTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("den-reval-\(UUID().uuidString)")
    }

    private let url = URL(string: "https://api.example/catalog.json")!
    private var request: URLRequest { URLRequest(url: url) }

    /// Seed a cache entry that is already stale but inside its stale-while-revalidate window, with validators,
    /// without going through the client.
    private func seedStale(_ store: DiskCacheStore, body: String,
                           etag: String? = "\"v1\"", lastModified: String? = nil) async {
        await store.store(Data(body.utf8), for: url.absoluteString, ttl: -1, etag: etag, lastModified: lastModified,
                          stale: .init(whileRevalidating: 3600, ifError: 3600))
    }

    /// The revalidation is a detached Task, so its effect lands after the call returns. Poll rather than
    /// sleep a fixed time: a fixed sleep is either flaky or slow, and usually both.
    private func settle(_ store: DiskCacheStore, until predicate: @escaping @Sendable (DiskCacheStore.Cached?) -> Bool,
                        _ what: String) async {
        for _ in 0..<200 {
            if predicate(await store.entry(for: url.absoluteString)) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("revalidation never \(what)")
    }

    @Test("a stale hit is served instantly, and the conditional GET carries the stored validators")
    func test_servesStaleAndSendsValidators() async throws {
        let store = DiskCacheStore(directory: tempDir())
        await seedStale(store, body: "old", etag: "\"abc\"", lastModified: "Wed, 21 Oct 2015 07:28:00 GMT")
        let mock = MockHTTPClient()
        mock.on("catalog", .status(304))
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        let (data, _) = try await client.data(for: request)
        #expect(data == Data("old".utf8), "the caller gets the stale body immediately, not a network wait")

        await settle(store, until: { $0?.isFresh == true }, "refreshed the entry")
        let conditional = mock.allRequests.last
        #expect(conditional?.value(forHTTPHeaderField: "If-None-Match") == "\"abc\"")
        #expect(conditional?.value(forHTTPHeaderField: "If-Modified-Since") == "Wed, 21 Oct 2015 07:28:00 GMT")
        // It must reach the ORIGIN, or URLCache could answer with a 200 and defeat our own validators.
        #expect(conditional?.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("304 keeps the cached body and refreshes its freshness")
    func test_304ReusesBody() async throws {
        let directory = tempDir()
        let store = DiskCacheStore(directory: directory)
        await seedStale(store, body: "old")
        let bodyFile = try #require(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).first)
        let storedBytes = try Data(contentsOf: bodyFile)
        let mock = MockHTTPClient()
        // A 304 carries no body; reusing the response's empty data would blank the cache.
        mock.on("catalog", MockHTTPClient.Stub.status(304).with(headers: [
            "Cache-Control": "max-age=7200, stale-while-revalidate=60",
            "ETag": "\"v2\"",
            "Last-Modified": "Wed, 21 Oct 2015 07:28:00 GMT"
        ]))
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        _ = try await client.data(for: request)
        await settle(store, until: { $0?.isFresh == true }, "refreshed the entry")

        let entry = await store.entry(for: url.absoluteString)
        #expect(entry?.data == Data("old".utf8), "a 304 must not replace the body with an empty one")
        #expect(entry?.etag == "\"v2\"", "a rotated validator is adopted")
        #expect(entry?.lastModified == "Wed, 21 Oct 2015 07:28:00 GMT")
        #expect(try Data(contentsOf: bodyFile) == storedBytes,
                "metadata-only revalidation must not rewrite the cached payload file")
        #expect(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .contains { $0.pathExtension == "metadata" }, "the refreshed headers live in a small sidecar")
        await store.evictHotEntry(url.absoluteString)
        let cold = await store.entry(for: url.absoluteString)
        #expect(cold?.data == Data("old".utf8) && cold?.etag == "\"v2\"" && cold?.isFresh == true,
                "a cold disk read overlays the metadata sidecar on the unchanged body")
        try storedBytes.write(to: bodyFile, options: .atomic)
        await store.evictHotEntry(url.absoluteString)
        let externallyReplaced = await store.entry(for: url.absoluteString)
        #expect(externallyReplaced?.etag == "\"v1\"" && externallyReplaced?.isFresh == false,
                "a sidecar is bound to one atomic body file and cannot refresh a replacement left by a crash")
    }

    @Test("a 304 that changes to no-store removes the cached entity")
    func test_304NoStoreDropsBody() async throws {
        let store = DiskCacheStore(directory: tempDir())
        await seedStale(store, body: "old")
        let mock = MockHTTPClient().on(
            "catalog", MockHTTPClient.Stub.status(304).with(headers: ["Cache-Control": "no-store"])
        )
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        #expect(try await client.data(for: request).0 == Data("old".utf8),
                "the already-read copy may finish the revalidating request")
        await settle(store, until: { $0 == nil }, "removed an entity whose 304 says no-store")
    }

    @Test("a changed resource replaces the cached body")
    func test_200Replaces() async throws {
        let store = DiskCacheStore(directory: tempDir())
        await seedStale(store, body: "old")
        let mock = MockHTTPClient()
        mock.on("catalog", .ok(Data("new".utf8)))
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        let (served, _) = try await client.data(for: request)
        #expect(served == Data("old".utf8), "still stale-first — the replacement is for NEXT time")
        await settle(store, until: { $0?.data == Data("new".utf8) }, "stored the new body")
    }

    @Test("an origin that no longer serves the resource (4xx, or now no-store) drops the stored copy")
    func test_goneDropsEntry() async throws {
        for stub in [MockHTTPClient.Stub.status(401), .status(403), .status(404), .status(410),
                     MockHTTPClient.Stub.ok(Data("x".utf8)).with(headers: ["Cache-Control": "no-store"])] {
            let store = DiskCacheStore(directory: tempDir())
            await seedStale(store, body: "old")
            let mock = MockHTTPClient()
            mock.on("catalog", stub)
            let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

            _ = try await client.data(for: request)
            await settle(store, until: { $0 == nil }, "dropped the entry for HTTP \(stub.status)")
        }
    }

    @Test("a failing origin (5xx, 429, transport) keeps the stale body and backs off instead of being re-hit")
    func test_staleIfError() async throws {
        for stub in [MockHTTPClient.Stub.status(503), .status(429), .failure(URLError(.timedOut))] {
            let store = DiskCacheStore(directory: tempDir())
            await seedStale(store, body: "old")
            let mock = MockHTTPClient()
            mock.on("catalog", stub)
            let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

            _ = try await client.data(for: request)
            await settle(store, until: { $0?.isFresh == true }, "applied the backoff window")

            let entry = await store.entry(for: url.absoluteString)
            #expect(entry?.data == Data("old".utf8), "a failed revalidation must not lose the body")

            // The backoff is the point: a second read must NOT trigger another revalidation.
            let before = mock.requestCount
            _ = try await client.data(for: request)
            #expect(mock.requestCount == before, "a down origin is re-hit at most once per window")
        }
    }

    @Test("an error backoff updates metadata without rewriting the cached body")
    func test_errorHoldDoesNotRewriteBody() async throws {
        let directory = tempDir()
        let clock = TestTimeSource()
        let store = DiskCacheStore(directory: directory, time: clock)
        await seedStale(store, body: String(repeating: "payload", count: 10_000))
        let bodyFile = try #require(FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ).first)
        let storedBytes = try Data(contentsOf: bodyFile)
        let client = CachingHTTPClient(
            wrapping: MockHTTPClient().on(
                "catalog", .status(429).with(headers: ["Retry-After": "180"])
            ),
            store: store, ttl: 3600, time: clock
        )

        _ = try await client.data(for: request)
        await settle(store, until: { $0?.isFresh == true }, "applied the failure backoff")
        #expect(try Data(contentsOf: bodyFile) == storedBytes,
                "Retry-After/error holds must update only metadata")
        clock.advance(by: 61)
        #expect(await store.entry(for: url.absoluteString)?.isFresh == true,
                "an explicit Retry-After must win over the 60-second fallback")
        clock.advance(by: 120)
        #expect(await store.entry(for: url.absoluteString)?.isFresh == false)
    }

    @Test("a late metadata refresh cannot overwrite a replacement")
    func test_metadataRefreshIsGenerationFenced() async throws {
        let clock = TestTimeSource()
        let store = DiskCacheStore(directory: tempDir(), time: clock)
        await seedStale(store, body: "old", etag: "\"old\"")
        let old = try #require(await store.entry(for: url.absoluteString))
        // Atomic replacement can legitimately contain byte-identical data and validators. Its file generation,
        // not content equality, is what proves the in-flight 304 belongs to the prior response.
        await store.store(Data("old".utf8), for: url.absoluteString, ttl: 10, etag: "\"old\"")

        await store.refreshMetadata(of: old, for: url.absoluteString, ttl: 7200,
                                    etag: "\"late\"", lastModified: nil, status: 200,
                                    headers: ["ETag": "\"late\""], stale: .none)

        clock.advance(by: 11)
        let current = await store.entry(for: url.absoluteString)
        #expect(current?.data == Data("old".utf8) && current?.etag == "\"old\""
                && current?.isFresh == false,
                "an old 304 cannot refresh even a byte-identical newer 200")
    }

    @Test("a 206 is never stored — it would replay a byte range as a whole file")
    func test_partialNotStored() async throws {
        // This is the bug that broke OSHash range reads: a cached 206 comes back as a synthesized 200,
        // so a later full read is served 64 KiB and believes it.
        let store = DiskCacheStore(directory: tempDir())
        let mock = MockHTTPClient()
        mock.on("catalog", .partial(Data("chunk".utf8), from: 0, total: 100_000))
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        _ = try await client.data(for: request)
        #expect(await store.entry(for: url.absoluteString) == nil)
    }

    @Test("only one revalidation runs at a time for a key")
    func test_revalidationIsDeduped() async throws {
        let store = DiskCacheStore(directory: tempDir())
        await seedStale(store, body: "old")
        let mock = MockHTTPClient()
        mock.on("catalog", .status(304))
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        // Five concurrent stale reads. Without the store's begin/endRevalidation guard this is five
        // conditional GETs at an origin that is already the reason the entry went stale.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 { group.addTask { _ = try? await client.data(for: request) } }
        }
        await settle(store, until: { $0?.isFresh == true }, "refreshed the entry")
        #expect(mock.requestCount <= 2, "expected the revalidation to be deduped, saw \(mock.requestCount)")
    }

    @Test("a non-GET is never cached and never revalidated")
    func test_nonGETBypasses() async throws {
        let store = DiskCacheStore(directory: tempDir())
        var post = request
        post.httpMethod = "POST"
        let mock = MockHTTPClient()
        mock.on("catalog", .ok(Data("r".utf8)))
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        _ = try await client.data(for: post)
        _ = try await client.data(for: post)
        #expect(mock.requestCount == 2, "both POSTs must reach the origin")
        #expect(await store.entry(for: url.absoluteString) == nil)
    }

    @Test("boundedData shares the cache and keeps the cap on the revalidation")
    func test_boundedDataRevalidates() async throws {
        let store = DiskCacheStore(directory: tempDir())
        await seedStale(store, body: "old")
        let mock = MockHTTPClient()
        mock.on("catalog", .ok(Data("new".utf8)))
        let client = CachingHTTPClient(wrapping: mock, store: store, ttl: 3600)

        let (served, _) = try await client.boundedData(for: request, maxBytes: 1 << 20)
        #expect(served == Data("old".utf8))
        await settle(store, until: { $0?.data == Data("new".utf8) }, "stored the new body via boundedData")
    }
}
