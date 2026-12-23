import DenKit
import Foundation
import Testing
@testable import Den

/// The tag rows must be DEEP. `CLAUDE.md`: "Any list of titles … should return plenty and keep loading on
/// scroll — never a small fixed slice. A hard cap that leaves 20 results where hundreds exist reads as
/// broken/empty."
///
/// They were eight titles deep. `indexItems` asked the on-device index for 30 ids and passed them to
/// `Discovery.items(for:)`, whose `limit` defaults to **8** — so every subgenre and mood row on Home,
/// Movies and Series rendered eight posters and then exhausted, against label buckets holding hundreds
/// (712 titles carry Survival, 727 Campy/Cult). Nothing failed; the rows just looked empty.
///
/// The row now comes from atlas as drawable cards, so there is no hydration step to cap — the test that
/// counted hydrations is replaced by one that counts what the row actually asked for.
@MainActor
@Suite("Index tag rows are deep and paginate")
struct DiscoveryRowDepthTests {
    /// Answers `/index/row/…` with a page of cards cut from a 120-title bucket, and records every URL asked
    /// for, so a silent cap or a page that does not advance is visible.
    private final class RowServer: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        var asked: [URL] { lock.withLock { urls } }
        /// A realistic bucket, far deeper than a page.
        static let bucket = 120

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            lock.withLock { urls.append(url) }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let number = { (name: String) in items.first { $0.name == name }?.value.flatMap(Int.init) ?? 0 }
            let (skip, limit) = (number("skip"), number("limit"))
            // `min(skip, bucket)` as the lower bound too: a row paged past its end asks for a skip beyond the
            // bucket, and `2376..<120` is a crash, not an empty page.
            let page = (min(skip, Self.bucket)..<min(skip + limit, Self.bucket)).map { id in
                #"{"type":"movie","id":\#(id + 1),"title":"T\#(id + 1)","posterPath":"/p.jpg","year":2001}"#
            }
            let body = #"{"titles":[\#(page.joined(separator: ","))],"total":\#(Self.bucket)}"#
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }

    private final class FaultRowServer: HTTPClient, @unchecked Sendable {
        enum Answer: Sendable { case status(Int), body(String), timeout, cancelled }
        private let lock = NSLock()
        private var answers: [Answer]
        private var urls: [URL] = []
        var asked: [URL] { lock.withLock { urls } }

        init(_ answers: [Answer]) { self.answers = answers }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let answer = lock.withLock { () -> Answer in
                urls.append(request.url!)
                return answers.count > 1 ? answers.removeFirst() : answers[0]
            }
            switch answer {
            case .timeout: throw URLError(.timedOut)
            case .cancelled: throw CancellationError()
            case .status(let status):
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status,
                                                httpVersion: nil, headerFields: nil)!)
            case .body(let body):
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                                                        httpVersion: nil, headerFields: nil)!)
            }
        }
    }

    private func atlas(_ server: RowServer) -> AtlasIndex {
        AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!)
    }

    @Test("a tag row's first page is a full shelf, not eight posters")
    func firstPageIsDeep() async throws {
        let server = RowServer()
        let page = try await DiscoveryRowFactory.indexItems(
            atlas: atlas(server), axis: "subgenre", label: "Slasher", type: .movie, page: 1)
        #expect(page.count > 8, "eight is the silent default that made every tag row look empty")
        #expect(page.count == 24)
        // The card arrives drawable: no per-title hydration, so nothing can cap the page on the way back.
        #expect(server.asked.count == 1)
        #expect(page.allSatisfy { $0.posterPath != nil })
    }

    @Test("a tag row keeps loading on scroll instead of exhausting after page 1")
    func rowPaginates() async throws {
        let server = RowServer()
        let index = atlas(server)
        let first = try await DiscoveryRowFactory.indexItems(
            atlas: index, axis: "subgenre", label: "Slasher", type: .movie, page: 1)
        let second = try await DiscoveryRowFactory.indexItems(
            atlas: index, axis: "subgenre", label: "Slasher", type: .movie, page: 2)
        #expect(!second.isEmpty, "page 2 used to return [] — the row stopped at one page")
        #expect(Set(first.map(\.identifier)).isDisjoint(with: second.map(\.identifier)),
                "pages must not repeat titles")
        // The page number has to reach the server as a `skip`, or every page is page one.
        #expect(server.asked.last?.query?.contains("skip=24") == true)
    }

    @Test("paging past the bucket ends the row rather than repeating it")
    func exhaustsCleanly() async throws {
        let empty = try await DiscoveryRowFactory.indexItems(
            atlas: atlas(RowServer()), axis: "subgenre", label: "Slasher", type: .movie, page: 99)
        #expect(empty.isEmpty)
    }

    @Test("no dataset addon is an empty row, not a crash or a hang")
    func noAtlas() async throws {
        let empty = try await DiscoveryRowFactory.indexItems(
            atlas: nil, axis: "mood", label: "Cozy", type: .tv, page: 1)
        #expect(empty.isEmpty)
    }

    @Test("catalog rows preserve outage kinds, retry the exact page, and never turn cancellation into failure")
    func failuresAndRetryStayTyped() async throws {
        for answer in [FaultRowServer.Answer.status(404), .status(503), .body("not json"), .timeout] {
            let atlas = AtlasIndex(httpClient: FaultRowServer([answer]),
                                   baseURL: URL(string: "https://atlas.example")!)
            await #expect(throws: AtlasPresentationError.unavailable) {
                _ = try await DiscoveryRowFactory.indexItems(
                    atlas: atlas, axis: "mood", label: "Cozy", type: .tv, page: 2)
            }
        }

        let cancelled = AtlasIndex(httpClient: FaultRowServer([.cancelled]),
                                   baseURL: URL(string: "https://atlas.example")!)
        await #expect(throws: CancellationError.self) {
            _ = try await DiscoveryRowFactory.indexItems(
                atlas: cancelled, axis: "mood", label: "Cozy", type: .tv, page: 2)
        }

        let recoveredBody = #"{"titles":[{"type":"series","id":7,"title":"Recovered","posterPath":"/7.jpg"}],"total":40}"#
        let recovery = FaultRowServer([.status(503), .body(recoveredBody)])
        let recoveringAtlas = AtlasIndex(httpClient: recovery, baseURL: URL(string: "https://atlas.example")!)
        await #expect(throws: AtlasPresentationError.unavailable) {
            _ = try await DiscoveryRowFactory.indexItems(
                atlas: recoveringAtlas, axis: "mood", label: "Cozy", type: .tv, page: 2)
        }
        let page = try await DiscoveryRowFactory.indexItems(
            atlas: recoveringAtlas, axis: "mood", label: "Cozy", type: .tv, page: 2)
        #expect(page.map(\.identifier) == [MediaIdentifier(7, .tv)])
        #expect(recovery.asked.count == 2)
        #expect(recovery.asked.allSatisfy { $0.query?.contains("skip=24") == true },
                "Retry asks the failed cursor instead of skipping or restarting it")
    }

    @Test("restricted filter rows fail closed, recover to authoritative empty, and never use TMDB")
    func restrictedFilterFailureDoesNotFallback() async throws {
        let empty = #"{"titles":[],"total":0,"order":"v1","ignored":[],"coverage":{}}"#
        let server = FaultRowServer([.status(503), .body(empty)])
        let policy = AtlasPolicyScope(.init(maximumAge: 7, unknownRatings: .block, kidAudience: .child))
        let atlas = AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!,
                               policy: policy)
        let category = DiscoveryCategory(
            id: "genre-16-movie", title: "Animation", mediaType: .movie,
            source: .discover(DiscoverQuery(mediaType: .movie, genres: [16]))
        )
        let loader = DiscoveryRowFactory.loader(for: category, discovery: MockDiscovery(), atlas: atlas)

        await #expect(throws: AtlasPresentationError.unavailable) { _ = try await loader(1) }
        #expect(try await loader(1).isEmpty,
                "a valid empty Atlas answer stays empty instead of exposing unchecked TMDB titles")
        #expect(server.asked.count == 2, "one request per attempt; no polling or fallback fan-out")
        #expect(server.asked.allSatisfy { $0.path.contains("/index/filter/movie/titles.json") })
    }
}
