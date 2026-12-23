import DenKit
import Foundation
import Testing
@testable import Den

/// Focus resting on a poster fetches that title's details through the shared HTTP cache, so opening it does not
/// ask TMDB again: a page opened after the prefetch reads the cached answer, and one opened while it is in flight
/// joins it — even when focus has moved on and cancelled the prefetch.
@MainActor
@Suite("Detail prefetch on focus")
struct DetailPrefetchTests {
    /// TMDB's detail answer for one movie; every request for it waits at a gate until `open()`.
    private final class HeldDetail: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var held: [CheckedContinuation<Void, Never>] = []
        private var started: [CheckedContinuation<Void, Never>] = []
        private(set) var detailRequests = 0

        func open() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                defer { held = [] }
                return held
            }
            waiting.forEach { $0.resume() }
        }

        /// Returns once a detail request has been sent.
        func untilAsked() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if detailRequests > 0 { lock.unlock(); continuation.resume(); return }
                started.append(continuation)
                lock.unlock()
            }
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            guard url.path.hasSuffix("/movie/550") else {
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                detailRequests += 1
                defer { started = [] }
                return started
            }
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isOpen { lock.unlock(); continuation.resume(); return }
                held.append(continuation)
                lock.unlock()
            }
            let body = """
            {"id":550,"title":"Fight Club","overview":"o","vote_average":8,"genres":[],"poster_path":"/p.jpg",
             "release_date":"1999-10-15","credits":{"cast":[],"crew":[]},
             "recommendations":{"page":1,"results":[],"total_pages":1,"total_results":0}}
            """
            let headers = ["Cache-Control": "max-age=3600", "Content-Type": "application/json"]
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            try await data(for: request)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    private let id = MediaIdentifier(550, .movie)

    private func discovery(_ http: HeldDetail) -> TMDBDiscovery {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("prefetch-\(UUID().uuidString)")
        let cached = CachingHTTPClient(wrapping: http, store: DiskCacheStore(directory: directory), ttl: 3600)
        return TMDBDiscovery(client: TMDBClient(httpClient: cached, apiKey: "k"))
    }

    @Test("a page opened after the prefetch reads its answer from the cache")
    func test_openAfterPrefetchAsksOnce() async {
        let http = HeldDetail()
        http.open()
        let discovery = discovery(http)
        await discovery.prefetchDetail(id)

        let page = DetailModel(id: id, discovery: discovery)
        await page.load()
        guard case .loaded(let bundle) = page.state else { Issue.record("the page did not load"); return }
        #expect(bundle.detail.title == "Fight Club")
        #expect(http.detailRequests == 1, "the page read the prefetched answer")
    }

    @Test("focus moving on cancels the prefetch's caller, not its request: the answer is still cached")
    func test_cancelledPrefetchStillCaches() async {
        let http = HeldDetail()
        let discovery = discovery(http)
        let prefetch = Task(priority: .utility) { await discovery.prefetchDetail(id) }
        await http.untilAsked()
        prefetch.cancel()   // focus moved on while TMDB had not answered
        http.open()
        await prefetch.value   // returns once the shared fetch has settled and been stored

        let page = DetailModel(id: id, discovery: discovery)
        await page.load()
        guard case .loaded = page.state else { Issue.record("the page did not load"); return }
        #expect(http.detailRequests == 1, "the page read what the cancelled prefetch fetched")
    }
}
