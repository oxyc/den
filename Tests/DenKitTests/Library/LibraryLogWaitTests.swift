import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

/// `LibraryLog.waitForChanges`: the held read the TV polls while in front (den-spec library-v2 §2).
@Suite("Library log: held change polls")
struct LibraryLogWaitTests {
    /// Passes every request to `FakeLibraryEdge`, keeping the `/changes` ones.
    private final class Recording: HTTPClient, @unchecked Sendable {
        let edge = FakeLibraryEdge()
        private let log = Mutex<[URLRequest]>([])
        var changes: [URLRequest] { log.withLock { $0 } }
        /// den-edge's bulk lane refusing reads, as a busy box does while its control lane still answers.
        let busy = Mutex(false)

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            if request.url?.path.hasSuffix("/changes") == true {
                log.withLock { $0.append(request) }
                if busy.withLock({ $0 }), let url = request.url {
                    return (Data(#"{"error":"server_busy"}"#.utf8),
                            try #require(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)))
                }
            }
            return try await edge.data(for: request)
        }
    }

    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 7, count: 32)))
    private let http = Recording()
    private let dune = MediaIdentifier(693134, .movie)
    private let severance = MediaIdentifier(95396, .tv)
    private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_789_000_000 + seconds) }

    private func device(_ id: String, store: any LibraryStore = InMemoryLibraryStore()) throws -> LibraryLog {
        let client = LibraryLogClient(http: http, baseURL: URL(string: "https://edge.example")!, keys: keys)
        return try LibraryLog(store: store, client: client, keys: keys, device: id, statePath: ":memory:")
    }

    @Test("asks den-edge to hold one row from its head, with a timeout that outlasts the hold")
    func test_request() async throws {
        let tv = try device("aaaaaaaaaaaaaaaa", store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(0)),
        ]))
        await tv.sync()
        _ = await tv.waitForChanges(wait: 25)
        let request = try #require(http.changes.last)
        let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first { $0.name == "wait" }?.value == "25")
        #expect(query.first { $0.name == "limit" }?.value == "1")
        #expect(query.first { $0.name == "since" }?.value == String(await tv.head))
        #expect(request.timeoutInterval == 35)
        #expect(request.heldTimeout == 35, "so ResilientHTTPClient keeps the longer timeout")
        #expect(request.value(forHTTPHeaderField: "x-den-generation") == "gen1")
    }

    @Test("another device's write is news; the TV's own writes and an up-to-date log are not")
    func test_news() async throws {
        let store = InMemoryLibraryStore([LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(0))])
        let tv = try device("aaaaaaaaaaaaaaaa", store: store)
        await tv.sync()
        #expect(await tv.waitForChanges(wait: 25) == .quiet, "up to date")

        try await store.upsert(LibraryRecord(id: severance, status: .watchlist, addedAt: at(10), at: at(10)))
        await tv.sync()
        #expect(await tv.waitForChanges(wait: 25) == .quiet, "its own write, already pushed, is not news")

        let phone = try device("bbbbbbbbbbbbbbbb", store: InMemoryLibraryStore([
            LibraryRecord(id: MediaIdentifier(550, .movie), status: .watchlist, addedAt: at(20), at: at(20)),
        ]))
        await phone.sync()
        #expect(await tv.waitForChanges(wait: 25) == .changed, "the phone's add is")
        await tv.sync()
        #expect(await tv.waitForChanges(wait: 25) == .quiet, "and once pulled, isn't")
    }

    @Test("another generation is news; a library nobody has written is never held")
    func test_generationAndMissing() async throws {
        let empty = try device("aaaaaaaaaaaaaaaa")
        http.edge.state.withLock { $0.missing = true }
        #expect(await empty.waitForChanges(wait: 25) == .unheld, "den-edge doesn't hold it: the poll's cadence applies")

        http.edge.state.withLock { $0.missing = false }
        let tv = try device("cccccccccccccccc", store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(0)),
        ]))
        await tv.sync()
        #expect(await tv.waitForChanges(wait: 25) == .quiet)
        http.edge.state.withLock { $0.generation = "restored" }
        #expect(await tv.waitForChanges(wait: 25) == .changed)
    }

    /// `pullToHead` says whether a pull read den-edge's log to its head, which `pull`'s count of changed records can't:
    /// a busy den-edge and a quiet log both count 0. A generation change is read from zero, but counts only on the next
    /// pull, once the push wrote this device's rows back (den-spec recovery §7).
    @Test("reads to the head only when den-edge answered, and not across a generation change or a missing library")
    func test_pullToHead() async throws {
        let tv = try device("aaaaaaaaaaaaaaaa", store: InMemoryLibraryStore([
            LibraryRecord(id: dune, status: .watchlist, addedAt: at(0), at: at(0)),
        ]))
        await tv.sync()
        #expect(await tv.pullToHead())
        #expect(await tv.pullToHead(), "nothing new is still read to the head")
        http.busy.withLock { $0 = true }
        #expect(await !tv.pullToHead(), "a 503")
        http.busy.withLock { $0 = false }
        http.edge.state.withLock { $0.generation = "restored" }
        #expect(await !tv.pullToHead(), "the pull that met the new generation")
        #expect(await tv.generationChanges == 1)
        await tv.sync()
        #expect(await tv.pullToHead(), "the next pull, after the write-back")

        let nowhere = LibraryLogClient(http: FakeLibraryEdge(missing: true), baseURL: URL(string: "https://edge.example")!,
                                       keys: keys)
        let gone = try LibraryLog(store: InMemoryLibraryStore(), client: nowhere, keys: keys, device: "bbbbbbbbbbbbbbbb",
                                  statePath: ":memory:")
        #expect(await !gone.pullToHead(), "no log at den-edge is not a head")
    }

    /// Answers every request with `answer`.
    private struct Answering: HTTPClient {
        let answer: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try answer(request) }
    }

    private func log(answering answer: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse))
        throws -> LibraryLog {
        let client = LibraryLogClient(http: Answering(answer: answer), baseURL: URL(string: "https://edge.example")!,
                                      keys: keys)
        return try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys, device: "aaaaaaaaaaaaaaaa",
                              statePath: ":memory:")
    }

    private static func status(_ code: Int, _ body: String = "{}") -> @Sendable (URLRequest) throws -> (Data, HTTPURLResponse) {
        { request in
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test("a failed read is a failure, never a quiet answer, for the poll to back off", arguments: [
        "unreachable", "timed out", "503", "426",
    ])
    func test_failure(_ kind: String) async throws {
        let answer: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse) = switch kind {
        case "unreachable": { _ in throw URLError(.notConnectedToInternet) }
        case "timed out": { _ in throw URLError(.timedOut) }
        case "503": Self.status(503, #"{"error":"server_busy"}"#)
        default: Self.status(426, #"{"error":"upgrade_required","min":9}"#)
        }
        let failing = try log(answering: answer)
        #expect(await failing.waitForChanges(wait: 25) == .failed)
    }

    @Test("a library that moved is news for a pull, which records it")
    func test_moved() async throws {
        let moved = try log(answering: Self.status(410, #"{"error":"library_moved"}"#))
        #expect(await moved.waitForChanges(wait: 25) == .changed)
    }

    @Test("a read cancelled with its task is cancelled; one cancelled under a live task is a failure")
    func test_cancelled() async throws {
        let cancelling = try log(answering: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw URLError(.cancelled)
        })
        #expect(await Task { await cancelling.waitForChanges(wait: 25) }.value == .cancelled)
        let dropped = try log(answering: { _ in throw URLError(.cancelled) })
        #expect(await dropped.waitForChanges(wait: 25) == .failed)
    }
}
