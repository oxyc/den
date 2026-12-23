import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// den-spec's inbox vectors (the `spec/` submodule): messages Den Web seals, opened here.
@Suite("Inbox v1: a paired device's sealed messages (den-spec)")
struct InboxSealTests {
    private struct Vectors: Decodable {
        struct Case: Decodable { let nonce: String; let plaintext: String; let sealed: String }
        let linkKey: String
        let enc: String
        let cases: [Case]
        let device: Case
    }

    private let vectors: Vectors
    private let base = URL(string: "https://edge.example")!
    /// Two minutes after the first vector was sent.
    private let now = Date(timeIntervalSince1970: 1_789_000_120)

    init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: root.appending(path: "spec/vectors/inbox-v1.json")))
    }

    private var key: SymmetricKey {
        get throws { SymmetricKey(data: try #require(LibraryWire.fromHex(vectors.enc))) }
    }

    private func seal(_ message: String, id: String, sentAt: Date, key: SymmetricKey) throws -> String {
        let milliseconds = Int64(sentAt.timeIntervalSince1970 * 1_000)
        let envelope = #"{"id":"\#(id)","sentAt":\#(milliseconds),"message":\#(message)}"#
        let box = try AES.GCM.seal(Data(envelope.utf8), using: key,
                                   authenticating: Data("den/inbox/v1".utf8))
        return LibraryWire.base64url(try #require(box.combined))
    }

    private func body(_ sealed: [String]) -> String {
        #"{"messages":["# + sealed.map { #"{"sealed":"\#($0)"}"# }.joined(separator: ",") + "]}"
    }

    private func replayGuard() throws -> InboxReplayGuard {
        InboxReplayGuard(defaults: try #require(UserDefaults(suiteName: "inbox-transport-\(UUID())")))
    }

    @Test("the link key derives the sealing key, and the vectors open")
    func test_vectorsOpen() throws {
        let derived = Pairing.linkEncryptionKey(try #require(LibraryWire.fromHex(vectors.linkKey))).withUnsafeBytes { Data($0) }
        #expect(LibraryWire.hex(derived) == vectors.enc)
        let first = try #require(InboxClient.open(vectors.cases[0].sealed, key: try key, now: now))
        #expect(first.id == "00112233445566778899aabbccddeeff")
        #expect(first.message == .watchlist(WatchlistPush(tmdbId: 550, mediaType: .movie, title: "Fight Club",
                                                          posterPath: nil, year: 1999)))
        // A play's time and result secret are the sealed envelope's.
        let second = try #require(InboxClient.open(vectors.cases[1].sealed, key: try key, now: now))
        #expect(second.message == .play(PlayPush(tmdbId: 1399, mediaType: .tv, title: "Game of Thrones", season: 1,
                                                 episode: 2, sentAt: Date(timeIntervalSince1970: 1_789_000_060),
                                                 requestID: second.id)))
        let device = try #require(InboxClient.open(vectors.device.sealed, key: try key, now: now))
        #expect(device.message == .device(name: "Mac · Chrome", deviceID: "0011223344556677"))
    }

    @Test("a paired link takes only sealed messages, each once")
    func test_drainPaired() async throws {
        let first = vectors.cases[0].sealed, second = vectors.cases[1].sealed
        let body = #"{"messages":[{"type":"tmdbKey","key":"from den-edge"},{"sealed":"\#(first)"},"#
            + #"{"sealed":"\#(first)"},{"sealed":"\#(second)"}]}"#
        let client = InboxClient(http: MockHTTPClient().on("/inbox/drain", .json(body, status: 200)), baseURL: base)
        let replay = InboxReplayGuard(defaults: try #require(UserDefaults(suiteName: "inbox-seal-\(UUID())")))
        let messages = await client.drain(inboxKey: "abc123def456", sealKey: try key, replay: replay, now: now)
        #expect(messages.count == 2)
        #expect(!messages.contains(.tmdbKey("from den-edge")))
        // den-edge handing the same queue over again changes nothing.
        #expect(await client.drain(inboxKey: "abc123def456", sealKey: try key, replay: replay, now: now).isEmpty)
    }

    @Test("sealed pause and bounded skips decode with the authenticated envelope time")
    func test_transportValid() async throws {
        let encryptionKey = try key
        let messages = [
            #"{"type":"transport","action":"pause","tmdbId":1396,"mediaType":"tv","season":2,"episode":4}"#,
            #"{"type":"transport","action":"skip","tmdbId":1396,"mediaType":"tv","season":2,"episode":4,"offsetSeconds":-600}"#,
            #"{"type":"transport","action":"skip","tmdbId":1396,"mediaType":"tv","season":2,"episode":4,"offsetSeconds":600}"#,
        ]
        let sentAt = now.addingTimeInterval(-5)
        let sealed = try messages.enumerated().map { index, message in
            try seal(message, id: String(format: "%032x", index + 1), sentAt: sentAt, key: encryptionKey)
        }
        let mock = MockHTTPClient().on("/inbox/drain", .json(body(sealed), status: 200))
        let opened = await InboxClient(http: mock, baseURL: base).drain(
            inboxKey: "abc123def456", sealKey: encryptionKey, replay: try replayGuard(), now: now)
        #expect(opened == [
            .transport(PlaybackTransportPush(action: .pause, tmdbId: 1396, mediaType: .tv,
                                               season: 2, episode: 4, sentAt: sentAt)),
            .transport(PlaybackTransportPush(action: .skip, tmdbId: 1396, mediaType: .tv,
                                               season: 2, episode: 4, offsetSeconds: -600, sentAt: sentAt)),
            .transport(PlaybackTransportPush(action: .skip, tmdbId: 1396, mediaType: .tv,
                                               season: 2, episode: 4, offsetSeconds: 600, sentAt: sentAt)),
        ])
    }

    @Test("sealed transport rejects malformed actions, fields and out-of-range skips")
    func test_transportMalformed() async throws {
        let encryptionKey = try key
        let malformed = [
            #"{"type":"transport","action":"skip","tmdbId":1396,"mediaType":"tv"}"#,
            #"{"type":"transport","action":"skip","tmdbId":1396,"mediaType":"tv","offsetSeconds":600.001}"#,
            #"{"type":"transport","action":"skip","tmdbId":1396,"mediaType":"tv","offsetSeconds":-600.001}"#,
            #"{"type":"transport","action":"pause","tmdbId":1396,"mediaType":"tv","offsetSeconds":1}"#,
            #"{"type":"transport","action":"seek","tmdbId":1396,"mediaType":"tv"}"#,
            #"{"type":"transport","action":"play","tmdbId":1396,"mediaType":"person"}"#,
            #"{"type":"transport","action":"play","mediaType":"movie"}"#,
        ]
        let sealed = try malformed.enumerated().map { index, message in
            try seal(message, id: String(format: "%032x", index + 20), sentAt: now, key: encryptionKey)
        }
        let mock = MockHTTPClient().on("/inbox/drain", .json(body(sealed), status: 200))
        let opened = await InboxClient(http: mock, baseURL: base).drain(
            inboxKey: "abc123def456", sealKey: encryptionKey, replay: try replayGuard(), now: now)
        #expect(opened.isEmpty)
    }

    @Test("sealed transport enforces envelope freshness, lowercase ids and replay protection")
    func test_transportFreshnessAndReplay() async throws {
        let encryptionKey = try key
        let message = #"{"type":"transport","action":"pause","tmdbId":550,"mediaType":"movie"}"#
        let fresh = try seal(message, id: "00112233445566778899aabbccddeeff",
                             sentAt: now.addingTimeInterval(-5), key: encryptionKey)
        let old = try seal(message, id: "10112233445566778899aabbccddeeff",
                           sentAt: now.addingTimeInterval(-InboxClient.sealWindow - 1), key: encryptionKey)
        let ahead = try seal(message, id: "20112233445566778899aabbccddeeff",
                             sentAt: now.addingTimeInterval(InboxClient.sealAhead + 1), key: encryptionKey)
        let uppercaseID = try seal(message, id: "A0112233445566778899aabbccddeeff",
                                   sentAt: now, key: encryptionKey)
        let mock = MockHTTPClient().on("/inbox/drain", .json(body([fresh, fresh, old, ahead, uppercaseID]), status: 200))
        let replay = try replayGuard()
        let client = InboxClient(http: mock, baseURL: base)
        let first = await client.drain(inboxKey: "abc123def456", sealKey: encryptionKey,
                                       replay: replay, now: now)
        #expect(first == [
            .transport(PlaybackTransportPush(action: .pause, tmdbId: 550, mediaType: .movie,
                                               season: nil, episode: nil,
                                               sentAt: now.addingTimeInterval(-5))),
        ])
        let repeated = await client.drain(inboxKey: "abc123def456", sealKey: encryptionKey,
                                          replay: replay, now: now)
        #expect(repeated.isEmpty)
    }

    @Test("a multi-key drain opens each queue under its own link: sealed-only and replay-guarded when paired")
    func test_drainManyPaired() async throws {
        let first = vectors.cases[0].sealed
        let body = #"{"queues":[[{"type":"tmdbKey","key":"from den-edge"},{"sealed":"\#(first)"},{"sealed":"\#(first)"}],"#
            + #"[{"type":"tmdbKey","key":"unpaired"}]]}"#
        let client = InboxClient(http: MockHTTPClient().on("/inbox/drain", .json(body, status: 200)), baseURL: base)
        let replay = InboxReplayGuard(defaults: try #require(UserDefaults(suiteName: "inbox-seal-\(UUID())")))
        let links = [InboxLink(inboxKey: "abc123def4560000", sealKey: try key), InboxLink(inboxKey: "0000abc123def456")]
        let queues = await client.drain(links: links, replay: replay, now: now)
        #expect(queues.map(\.count) == [1, 1])
        #expect(queues[1] == [.tmdbKey("unpaired")])
        #expect(await client.drain(links: links, replay: replay, now: now)[0].isEmpty, "already applied")
    }

    @Test("a sealed message too old, too far ahead, or under another key is refused")
    func test_refused() throws {
        let sealed = vectors.cases[0].sealed
        let sent = Date(timeIntervalSince1970: 1_789_000_000)
        #expect(InboxClient.open(sealed, key: try key, now: sent.addingTimeInterval(InboxClient.sealWindow + 1)) == nil)
        #expect(InboxClient.open(sealed, key: try key, now: sent.addingTimeInterval(-2 * 24 * 60 * 60)) == nil)
        #expect(InboxClient.open(sealed, key: SymmetricKey(size: .bits256), now: now) == nil)
        #expect(InboxClient.open("not base64url!", key: try key, now: now) == nil)
    }

    @Test("an applied id is remembered for the queue's week")
    func test_replayGuard() throws {
        let defaults = try #require(UserDefaults(suiteName: "inbox-replay-\(UUID())"))
        #expect(InboxReplayGuard(defaults: defaults).admit("a", now: now))
        #expect(!InboxReplayGuard(defaults: defaults).admit("a", now: now))
        #expect(InboxReplayGuard(defaults: defaults).admit("a", now: now.addingTimeInterval(InboxClient.sealWindow + 1)))
    }
}
