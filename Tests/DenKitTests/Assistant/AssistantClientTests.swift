import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("Assistant queue: the client and the action it carries")
struct AssistantClientTests {
    /// Answers every request with one scripted status and body, or fails the transport.
    final class Scripted: HTTPClient, @unchecked Sendable {
        let status: Int
        let body: String
        let headers: [String: String]
        let fails: Bool
        let seen = Mutex<[URLRequest]>([])

        init(status: Int = 200, body: String = "{}", headers: [String: String] = [:], fails: Bool = false) {
            self.status = status; self.body = body; self.headers = headers; self.fails = fails
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            seen.withLock { $0.append(request) }
            if fails { throw URLError(.notConnectedToInternet) }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                     headerFields: headers)!)
        }
    }

    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 9, count: 32)))

    private func client(_ http: Scripted) -> AssistantClient {
        AssistantClient(http: http, baseURL: URL(string: "https://edge.example")!, keys: keys)
    }

    @Test("a drain sends the member proof and the wait, and reads the messages")
    func test_drain() async {
        let http = Scripted(body: #"{"messages":[{"seq":3,"sealed":"abc"}]}"#)
        #expect(await client(http).drain(wait: 25) == .messages([AssistantMessage(seq: 3, sealed: "abc")]))
        let request = http.seen.withLock { $0.first }
        #expect(request?.url?.absoluteString == "https://edge.example/assistant/drain?wait=25")
        #expect(request?.httpMethod == "POST")
        #expect(request?.value(forHTTPHeaderField: "x-den-library-member") == "\(keys.id):\(keys.member)")
    }

    @Test("404 and 405 mean no queue; 429 names its wait; other answers and failures are retried later")
    func test_drainFailures() async {
        #expect(await client(Scripted(status: 404)).drain() == .unsupported)
        #expect(await client(Scripted(status: 405)).drain() == .unsupported)
        #expect(await client(Scripted(status: 429, headers: ["Retry-After": "30"])).drain() == .failed(retryAfter: 30))
        #expect(await client(Scripted(status: 429)).drain() == .failed(retryAfter: AssistantClient.defaultRetryAfter))
        #expect(await client(Scripted(status: 500)).drain() == .failed(retryAfter: nil))
        #expect(await client(Scripted(body: "not json")).drain() == .failed(retryAfter: nil))
        #expect(await client(Scripted(fails: true)).drain() == .failed(retryAfter: nil))
    }

    @Test("playback receipt authorization refusal is unavailable, while transport failures remain retryable")
    func playbackReceiptDrainFailures() async {
        #expect(await client(Scripted(status: 401)).drainPlaybackReceipts() == .unavailable)
        #expect(await client(Scripted(status: 403)).drainPlaybackReceipts() == .unavailable)
        #expect(await client(Scripted(status: 503)).drainPlaybackReceipts() == .failed(retryAfter: nil))
        #expect(await client(Scripted(fails: true)).drainPlaybackReceipts() == .failed(retryAfter: nil))
    }

    @Test("an acknowledgement posts the seq, and reports whether den-edge confirmed")
    func test_acknowledge() async {
        let http = Scripted()
        #expect(await client(http).acknowledge(upTo: 7))
        let request = http.seen.withLock { $0.first }
        #expect(request?.url?.path == "/assistant/ack")
        #expect(request?.httpBody.flatMap { String(data: $0, encoding: .utf8) } == #"{"upTo":7}"#)
        #expect(await client(Scripted(status: 500)).acknowledge(upTo: 7) == false)
        #expect(await client(Scripted(fails: true)).acknowledge(upTo: 7) == false)
    }

    @Test("a TV drains and acknowledges its own lane, naming it in the drain's body; the shared TV queue names none")
    func test_lane() async {
        let lane = AssistantLane(id: Pairing.assistantLane(Data(repeating: 4, count: 32)), name: "Living room")
        #expect(lane.id.count == 32 && lane.id.allSatisfy(\.isHexDigit))
        #expect(lane.id == Pairing.assistantLane(Data(repeating: 4, count: 32)), "the same key, the same lane")
        #expect(lane.id != Pairing.assistantLane(Data(repeating: 5, count: 32)), "a new key, a new lane")
        let http = Scripted(body: #"{"messages":[]}"#)
        _ = await client(http).drain(queue: .tv, lane: lane, wait: 25)
        _ = await client(http).acknowledge(upTo: 2, queue: .tv, lane: lane)
        _ = await client(http).drain(queue: .tv)
        let seen = http.seen.withLock { $0 }
        #expect(seen[0].url?.absoluteString == "https://edge.example/assistant/drain?queue=tv&tv=\(lane.id)&wait=25")
        #expect(seen[0].httpBody.flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) }
                == ["name": .string("Living room"), "results": .number(1)])
        #expect(seen[1].url?.absoluteString == "https://edge.example/assistant/ack?queue=tv&tv=\(lane.id)")
        #expect(seen[2].url?.absoluteString == "https://edge.example/assistant/drain?queue=tv")
        #expect(seen[2].httpBody == nil)
    }

    private func args(_ json: String) throws -> JSONValue {
        try JSONValue.parse(Data(json.utf8))
    }

    @Test("every op's arguments read as the action they name")
    func test_actions() throws {
        let tv = #"{"id":1399,"type":"tv"}"#
        let show = WireTitle(type: .tv, id: 1399)
        #expect(AssistantAction(op: "watchlist_remove", args: try args(#"{"title":\#(tv)}"#)) == .watchlistRemove(show))
        let episode = AssistantAction(op: "seen", args: try args(#"{"episode":2,"season":1,"title":\#(tv),"value":false}"#))
        #expect(episode == .seen(show, value: false, season: 1, episode: 2))
        #expect(AssistantAction(op: "rate", args: try args(#"{"title":\#(tv),"value":"dislike"}"#)) == .rate(show, .dislike))
        #expect(AssistantAction(op: "rate", args: try args(#"{"title":\#(tv),"value":null}"#)) == .rate(show, nil))
        #expect(AssistantAction(op: "rate", args: try args(#"{"title":\#(tv),"value":"seen"}"#)) == nil)
        #expect(AssistantAction(op: "rate", args: try args(#"{"title":\#(tv),"value":7}"#)) == nil)
        #expect(AssistantAction(op: "seen", args: try args(#"{"title":\#(tv)}"#)) == nil, "no value")
        #expect(AssistantAction(op: "explode", args: try args(#"{"title":\#(tv)}"#)) == nil)
        #expect(AssistantAction(op: "watchlist_add", args: try args(#"{"title":{"id":1.5,"type":"movie"}}"#)) == nil)
        #expect(AssistantAction(op: "watchlist_add", args: try args(#"{"title":{"id":1,"type":"person"}}"#)) == nil)
        #expect(AssistantAction(op: "watchlist_add", args: .null) == nil)
        #expect(AssistantAction.watchlistAdd(show).op == "watchlist_add")
        #expect(AssistantAction.rate(show, nil).op == "rate")
        #expect(AssistantAction.seen(show, value: true, season: nil, episode: nil).title == show)
    }
}
