import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `POST /inbox/drain` (den-spec inbox-v1): a TV drains every linked device's queue in one request, sixteen at
/// most, and falls back to a drain per key on a den-edge that predates the route.
@Suite("InboxClient: every linked device in one drain")
struct InboxDrainManyTests {
    private let base = URL(string: "https://edge.example")!
    private let now = Date(timeIntervalSince1970: 1_789_000_000)

    /// den-edge's inbox: each key's queue holds one watchlist push whose id is the key's index, so a queue that
    /// lands on the wrong link shows. `multi` is what `POST /inbox/drain` answers when it is not a drain.
    private final class Edge: HTTPClient, @unchecked Sendable {
        let multi = Mutex<(status: Int, headers: [String: String])?>(nil)
        private let log = Mutex<[URLRequest]>([])
        private let ids: [String: Int]

        init(keys: [String]) {
            ids = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($1, $0) })
        }

        var requests: [URLRequest] { log.withLock { $0 } }
        var posts: [[String]] {
            requests.filter { $0.httpMethod == "POST" }.compactMap { request in
                request.httpBody.flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) }?["keys"]
            }
        }
        var gets: Int { requests.filter { $0.httpMethod != "POST" }.count }

        func queue(_ key: String) -> [[String: Any]] {
            guard let id = ids[key] else { return [] }
            return [["type": "watchlist", "tmdbId": id, "mediaType": "movie", "title": key]]
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            log.withLock { $0.append(request) }
            var status = 200, headers: [String: String] = [:], body: Any
            if request.httpMethod == "POST" {
                if let refusal = multi.withLock({ $0 }) {
                    (status, headers) = refusal
                    body = ["error": "refused"]
                } else {
                    let keys = try JSONDecoder().decode([String: [String]].self, from: request.httpBody ?? Data())["keys"] ?? []
                    body = ["queues": keys.map(queue)]
                }
            } else {
                body = ["messages": queue(request.value(forHTTPHeaderField: DenEdgeLink.header) ?? "")]
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (try JSONSerialization.data(withJSONObject: body), response)
        }
    }

    private func keys(_ count: Int) -> [String] { (0..<count).map { String(format: "%016x", $0 + 1) } }
    private func ids(_ queues: [[CompanionMessage]]) -> [[Int]] {
        queues.map { $0.compactMap { if case .watchlist(let push) = $0 { push.tmdbId } else { nil } } }
    }

    @Test("seven links drain in one POST, and each queue comes back to its own link")
    func test_oneRequestIndexAligned() async throws {
        let keys = keys(7)
        let edge = Edge(keys: keys)
        let queues = await InboxClient(http: edge, baseURL: base).drain(links: keys.map { InboxLink(inboxKey: $0) }, now: now)
        #expect(edge.requests.count == 1)
        #expect(edge.posts == [keys])
        let request = try #require(edge.requests.first)
        #expect(request.url?.path == "/inbox/drain")
        #expect(request.value(forHTTPHeaderField: DenEdgeLink.header) == nil, "the keys travel in the body")
        #expect(ids(queues) == (0..<7).map { [$0] })
    }

    @Test("more than sixteen links go in chunks of sixteen, still aligned")
    func test_chunksOfSixteen() async {
        let keys = keys(20)
        let edge = Edge(keys: keys)
        let queues = await InboxClient(http: edge, baseURL: base).drain(links: keys.map { InboxLink(inboxKey: $0) }, now: now)
        #expect(edge.posts == [Array(keys[0..<16]), Array(keys[16...])])
        #expect(ids(queues) == (0..<20).map { [$0] })
    }

    @Test("an older den-edge (404 or 405) is drained key by key, and not asked again")
    func test_fallbackWithoutTheRoute() async {
        for status in [404, 405] {
            let keys = keys(3)
            let edge = Edge(keys: keys)
            edge.multi.withLock { $0 = (status, [:]) }
            let client = InboxClient(http: edge, baseURL: base)
            let links = keys.map { InboxLink(inboxKey: $0) }
            #expect(ids(await client.drain(links: links, now: now)) == [[0], [1], [2]], "\(status)")
            #expect((edge.posts.count, edge.gets) == (1, 3))
            _ = await client.drain(links: links, now: now)
            #expect((edge.posts.count, edge.gets) == (1, 6), "the next poll goes straight to per-key drains")
        }
    }

    @Test("a refused key set is drained key by key, and the multi-drain is tried again next poll")
    func test_refusedFallsBackPerKey() async {
        let keys = keys(2)
        let edge = Edge(keys: keys)
        edge.multi.withLock { $0 = (400, [:]) }
        let client = InboxClient(http: edge, baseURL: base)
        #expect(ids(await client.drain(links: keys.map { InboxLink(inboxKey: $0) }, now: now)) == [[0], [1]])
        edge.multi.withLock { $0 = nil }
        _ = await client.drain(links: keys.map { InboxLink(inboxKey: $0) }, now: now)
        #expect(edge.posts.count == 2)
    }

    @Test("a 429 stops the poll until its Retry-After has passed")
    func test_backsOffOn429() async {
        let keys = keys(2)
        let links = keys.map { InboxLink(inboxKey: $0) }
        let edge = Edge(keys: keys)
        edge.multi.withLock { $0 = (429, ["Retry-After": "30"]) }
        let client = InboxClient(http: edge, baseURL: base)
        #expect(ids(await client.drain(links: links, now: now)) == [[], []])
        #expect((edge.requests.count, edge.gets) == (1, 0), "a throttled drain is not retried key by key")
        edge.multi.withLock { $0 = nil }
        _ = await client.drain(links: links, now: now.addingTimeInterval(29))
        #expect(edge.requests.count == 1, "nothing is asked inside the wait")
        #expect(ids(await client.drain(links: links, now: now.addingTimeInterval(30))) == [[0], [1]])
        #expect(edge.requests.count == 2)
    }

    private func wait(_ request: URLRequest?) -> String? {
        request?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }?
            .first { $0.name == "wait" }?.value
    }

    @Test("a drain that fits one request may be held, with a timeout that outlasts the hold")
    func test_heldDrain() async throws {
        let keys = keys(7)
        let edge = Edge(keys: keys)
        let queues = await InboxClient(http: edge, baseURL: base)
            .drain(links: keys.map { InboxLink(inboxKey: $0) }, now: now, wait: 25)
        let request = try #require(edge.requests.first)
        #expect(wait(request) == "25")
        #expect(request.timeoutInterval == 35)
        #expect(request.heldTimeout == 35, "so ResilientHTTPClient keeps the longer timeout")
        #expect(ids(queues) == (0..<7).map { [$0] })

        let plain = Edge(keys: keys)
        _ = await InboxClient(http: plain, baseURL: base).drain(links: keys.map { InboxLink(inboxKey: $0) }, now: now)
        #expect(wait(plain.requests.first) == nil)
    }

    @Test("more than sixteen links are never held: a hold on the first chunk would delay the rest")
    func test_chunksAreNotHeld() async {
        let keys = keys(20)
        let edge = Edge(keys: keys)
        _ = await InboxClient(http: edge, baseURL: base).drain(links: keys.map { InboxLink(inboxKey: $0) }, now: now, wait: 25)
        #expect(edge.requests.count == 2)
        #expect(edge.requests.allSatisfy { wait($0) == nil })
    }

    /// What paces the held inbox poll: a throttled or failed drain must never read as a quiet held one.
    @Test("the held poll is told a message, a held empty drain, a failure and an unheld drain apart")
    func test_pollOutcomes() async {
        let links = keys(2).map { InboxLink(inboxKey: $0) }
        let full = InboxClient(http: Edge(keys: keys(2)), baseURL: base)
        #expect(await full.poll(links: links, now: now, wait: 25).outcome == .changed)

        let empty = InboxClient(http: Edge(keys: []), baseURL: base)
        #expect(await empty.poll(links: links, now: now, wait: 25).outcome == .quiet)
        #expect(await empty.poll(links: links, now: now).outcome == .unheld, "asked for no hold")

        let many = keys(20).map { InboxLink(inboxKey: $0) }
        #expect(await empty.poll(links: many, now: now, wait: 25).outcome == .unheld, "chunks are never held")

        let refused = Edge(keys: [])
        refused.multi.withLock { $0 = (400, [:]) }
        #expect(await InboxClient(http: refused, baseURL: base).poll(links: links, now: now, wait: 25).outcome == .unheld,
                "drained key by key, unheld")

        for status in [429, 503] {
            let failing = Edge(keys: [])
            failing.multi.withLock { $0 = (status, ["Retry-After": "30"]) }
            let client = InboxClient(http: failing, baseURL: base)
            #expect(await client.poll(links: links, now: now, wait: 25).outcome == .failed, "\(status)")
            if status == 429 {
                #expect(await client.poll(links: links, now: now, wait: 25).outcome == .unheld, "inside its Retry-After")
            }
        }

        struct Down: HTTPClient {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.timedOut) }
        }
        #expect(await InboxClient(http: Down(), baseURL: base).poll(links: links, now: now, wait: 25).outcome == .failed)
    }
}
