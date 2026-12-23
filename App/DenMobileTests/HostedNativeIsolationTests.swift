@testable import Den
import DenKit
import Foundation
import Testing

@MainActor
@Suite("Hosted native app isolation")
struct HostedNativeIsolationTests {
    @Test("installing system command handlers does not materialize the production mobile graph")
    func runtimeStaysLazy() {
        let runtime = MobileAppRuntime()
        #expect(!runtime.hasMaterializedState)
    }

    @Test("direct fixture construction uses isolated secure storage, defaults and files without network")
    func directFixtureIsIsolated() async throws {
        let http = CountingHTTP()
        let state = MobileAppState(http: http, testingLibrarySeed: [])
        #expect(state.hostedTestStorageRoot?.path.contains("den-mobile-hosted-tests") == true)
        #expect(state.hostedTestUsesInMemorySecureStore)
        #expect(!state.hostedTestUsesStandardDefaults)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!(await http.hasRequests))
    }

    @Test("a direct fixture with no injected directory opens its isolated local library")
    func directFixtureOpensIsolatedLocalLibrary() async {
        let state = MobileAppState(http: CountingHTTP())
        await state.start()
        #expect(state.startupError == nil)
        #expect(state.library != nil)
    }

    @Test("launch prunes a persistent disk cache namespace that is over its cap, off the main thread")
    func launchPrunesDiskCaches() async throws {
        let name = "den-mobile-prune-test-\(UUID().uuidString)"
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let directory = caches.appendingPathComponent("den").appendingPathComponent(name)
        let store = DiskCacheStore.persistent(named: name)
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<8 {
            await store.store(Data("entry \(index)".utf8), for: "key-\(index)", ttl: 3600)
        }
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).count
        #expect(before >= 8)

        let (done, finish) = AsyncStream<Bool>.makeStream()
        let state = MobileAppState(http: CountingHTTP())
        state.pruneDiskCaches = {
            DiskCacheStore.pruneAll(maxFilesPerCache: 3)
            finish.yield(Thread.isMainThread)
            finish.finish()
        }
        await state.start()
        // Only a launch that never prunes reaches this bound; a launch that does finishes the stream itself.
        let giveUp = Task {
            try? await Task.sleep(for: .seconds(30))
            finish.finish()
        }
        defer { giveUp.cancel() }
        var ranOnMainThread: Bool?
        for await onMain in done { ranOnMainThread = onMain }

        #expect(ranOnMainThread == false, "launch did not run the disk cache prune")
        let after = try FileManager.default.contentsOfDirectory(atPath: directory.path).count
        #expect(after <= 3)
    }

    @Test("saved Home rows stay inside this test process, not the app's shared Caches")
    func savedPresentationDirectoryIsIsolated() throws {
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        #expect(!SavedShelfStore.directory.path.hasPrefix(caches.path))
        #expect(SavedShelfStore.directory.path.contains("den-saved-home-"))
    }

    @Test("add-on route preparation is lazy and shared by all first request waiters")
    func routePreparationIsLazyAndShared() async throws {
        let http = CountingHTTP()
        let starts = Counter()
        let preparation = MobileAddonRoutePreparation {
            await starts.increment()
            try? await Task.sleep(for: .milliseconds(20))
        }
        let client = PreparedMobileAddonHTTPClient(inner: http, preparation: preparation)
        #expect(await starts.value == 0)

        let request = URLRequest(url: URL(string: "http://127.0.0.1:9876/manifest.json")!)
        async let first = client.data(for: request)
        async let second = client.data(for: request)
        _ = try await (first, second)
        #expect(await starts.value == 1)
        #expect(await http.count == 2)
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor CountingHTTP: HTTPClient {
    private(set) var count = 0
    var hasRequests: Bool { count >= 1 }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        count += 1
        return (Data(), HTTPURLResponse(
            url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil
        )!)
    }
}
