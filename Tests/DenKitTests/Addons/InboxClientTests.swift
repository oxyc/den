import CryptoKit
import Foundation
import Testing
@testable import DenKit

/// EPIC-companion-phone / COMP-07 — draining the phone's pushes: decode addon + watchlist
/// messages, drop malformed entries, degrade a miss to `[]` (never an error on the TV).
@Suite("InboxClient (companion)")
struct InboxClientTests {
    private let base = URL(string: "https://edge.example")!

    private struct AppendBody: Decodable { let sealed: String }

    private func appended(_ request: URLRequest?) throws -> String {
        let request = try #require(request)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/inbox/append")
        return try JSONDecoder().decode(AppendBody.self, from: try #require(request.httpBody)).sealed
    }

    @Test("drain decodes addon + watchlist messages")
    func test_inbox_decodesMessages() async {
        let body = """
        {"messages":[
          {"type":"watchlist","tmdbId":693134,"mediaType":"movie","title":"Dune: Part Two","posterPath":"/d.jpg","year":2024},
          {"type":"addon","manifestUrl":"https://addon.example/manifest.json"}
        ]}
        """
        let mock = MockHTTPClient().on("/inbox/drain", .json(body, status: 200))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages == [
            .watchlist(WatchlistPush(tmdbId: 693134, mediaType: .movie, title: "Dune: Part Two",
                                     posterPath: "/d.jpg", year: 2024)),
            .addon(URL(string: "https://addon.example/manifest.json")!),
        ])
        // The key travels in a header, never in the URL.
        #expect(mock.lastRequest?.value(forHTTPHeaderField: DenEdgeLink.header) == "abc123def456")
        #expect(mock.lastRequest?.url?.query == nil)
    }

    @Test("a legacy cleartext link rejects playback commands without dropping allowed messages")
    func test_inbox_legacyRejectsPlayback() async {
        let body = """
        {"messages":[
          {"type":"play","tmdbId":1396,"mediaType":"tv","title":"Breaking Bad","season":2,"episode":4},
          {"type":"transport","action":"pause","tmdbId":1396,"mediaType":"tv","season":2,"episode":4},
          {"type":"transport","action":"skip","tmdbId":1396,"mediaType":"tv","season":2,"episode":4,"offsetSeconds":-10},
          {"type":"transport","action":"skip","tmdbId":1396,"mediaType":"tv"},
          {"type":"watchlist","tmdbId":1396,"mediaType":"tv","title":"Breaking Bad"}
        ]}
        """
        let mock = MockHTTPClient().on("/inbox/drain", .json(body, status: 200))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages == [
            .watchlist(WatchlistPush(tmdbId: 1396, mediaType: .tv, title: "Breaking Bad",
                                     posterPath: nil, year: nil)),
        ])
    }

    @Test("decodes a tmdbKey message")
    func test_inbox_decodesTMDBKey() async {
        let mock = MockHTTPClient().on("/inbox/drain", .json(#"{"messages":[{"type":"tmdbKey","key":"abc123"}]}"#, status: 200))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages == [.tmdbKey("abc123")])
    }

    @Test("unlinking asks den-edge to erase the link's data, the key in a header")
    func test_inbox_forget() async {
        let mock = MockHTTPClient().on("/link", .json(#"{"forgotten":true}"#, status: 200))
        #expect(await InboxClient(http: mock, baseURL: base).forget(inboxKey: "abc123def456"))
        #expect(mock.lastRequest?.httpMethod == "DELETE")
        #expect(mock.lastRequest?.url?.path == "/link")
        #expect(mock.lastRequest?.value(forHTTPHeaderField: DenEdgeLink.header) == "abc123def456")
        let refused = MockHTTPClient().on("/link", .json("{}", status: 400))
        #expect(await InboxClient(http: refused, baseURL: base).forget(inboxKey: "abc123def456") == false)
    }

    @Test("decodes current and legacy device identity; drops empty names and malformed present ids")
    func test_inbox_decodesDevice() async {
        let body = #"{"messages":["#
            + #"{"type":"device","name":" Mac · Chrome ","deviceId":"a1b2c3d4e5f60718"},"#
            + #"{"type":"device","name":"Old browser"},"#
            + #"{"type":"device","name":"Bad","deviceId":"A1b2c3d4e5f60718"},"#
            + #"{"type":"device","name":"  "},{"type":"device"}]}"#
        let mock = MockHTTPClient().on("/inbox/drain", .json(body, status: 200))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages == [.device(name: "Mac · Chrome", deviceID: "a1b2c3d4e5f60718"),
                             .device(name: "Old browser", deviceID: nil)])
    }

    @Test("sends this device's stable identity sealed under the pairing link key")
    func test_inbox_sendsDeviceIdentity() async throws {
        let linkKey = Data(0..<32)
        let mock = MockHTTPClient().on("/inbox/append", .status(200))
        let now = Date(timeIntervalSince1970: 1_789_000_000)
        #expect(await InboxClient(http: mock, baseURL: base).sendDevice(
            linkKey: linkKey, name: " Bedroom TV ",
            deviceID: "a1b2c3d4e5f60718", now: now))
        let request = try #require(mock.lastRequest)
        #expect(request.value(forHTTPHeaderField: DenEdgeLink.header) == Pairing.linkCredential(linkKey))
        let sealed = try appended(request)
        let opened = try #require(InboxClient.open(sealed, key: Pairing.linkEncryptionKey(linkKey), now: now))
        #expect(opened.message == .device(name: "Bedroom TV", deviceID: "a1b2c3d4e5f60718"))
    }

    @Test("the typed watchlist sender is compatible with inbox-v1's key and message vector")
    func test_inbox_sendsWatchlistFromVectorKey() async throws {
        struct Vectors: Decodable {
            struct Case: Decodable { let plaintext: String }
            let linkKey: String
            let cases: [Case]
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let vectors = try JSONDecoder().decode(
            Vectors.self, from: Data(contentsOf: root.appending(path: "spec/vectors/inbox-v1.json")))
        let linkKey = try #require(LibraryWire.fromHex(vectors.linkKey))
        let expected = try #require(JSONSerialization.jsonObject(with: Data(vectors.cases[0].plaintext.utf8)) as? [String: Any])
        let expectedMessage = try #require(expected["message"] as? NSDictionary)
        let now = Date(timeIntervalSince1970: 1_789_000_000)
        let mock = MockHTTPClient().on("/inbox/append", .status(200))

        #expect(await InboxClient(http: mock, baseURL: base).sendWatchlist(
            linkKey: linkKey,
            push: WatchlistPush(tmdbId: 550, mediaType: .movie, title: "Fight Club",
                                posterPath: nil, year: 1999), now: now))

        let request = try #require(mock.lastRequest)
        #expect(request.value(forHTTPHeaderField: DenEdgeLink.header) == Pairing.linkCredential(linkKey))
        let sealed = try appended(request)
        let box = try AES.GCM.SealedBox(combined: try #require(LibraryWire.fromBase64url(sealed)))
        let plaintext = try AES.GCM.open(box, using: Pairing.linkEncryptionKey(linkKey),
                                        authenticating: Data("den/inbox/v1".utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        #expect(envelope["sentAt"] as? Int == 1_789_000_000_000)
        #expect((envelope["id"] as? String)?.range(of: #"^[0-9a-f]{32}$"#,
                                                   options: .regularExpression) != nil)
        #expect(envelope["message"] as? NSDictionary == expectedMessage)
        #expect(InboxClient.open(sealed, key: Pairing.linkEncryptionKey(linkKey), now: now)?.message
                == .watchlist(WatchlistPush(tmdbId: 550, mediaType: .movie, title: "Fight Club",
                                             posterPath: nil, year: 1999)))
    }

    @Test("play and transport use the household queue while watchlist uses the pairing link")
    func test_inbox_senderSeparatesQueueAuthorities() async throws {
        let linkKey = Data(0..<32)
        let playKey = Data(32..<64)
        let now = Date(timeIntervalSince1970: 1_789_000_000)
        let mock = MockHTTPClient().on("/inbox/append", .status(200))
        let client = InboxClient(http: mock, baseURL: base)

        #expect(await client.sendPlay(
            householdPlayKey: playKey,
            push: PlayPush(tmdbId: 1399, mediaType: .tv, title: "Game of Thrones", season: 1, episode: 2),
            now: now))
        #expect(await client.sendTransport(
            householdPlayKey: playKey,
            push: PlaybackTransportPush(action: .pause, tmdbId: 1399, mediaType: .tv,
                                        season: 1, episode: 2), now: now))
        #expect(await client.sendWatchlist(
            linkKey: linkKey,
            push: WatchlistPush(tmdbId: 550, mediaType: .movie, title: "Fight Club",
                                posterPath: nil, year: 1999), now: now))

        let requests = mock.allRequests
        #expect(requests.count == 3)
        #expect(requests[0].value(forHTTPHeaderField: DenEdgeLink.header) == Pairing.linkCredential(playKey))
        #expect(requests[1].value(forHTTPHeaderField: DenEdgeLink.header) == Pairing.linkCredential(playKey))
        #expect(requests[2].value(forHTTPHeaderField: DenEdgeLink.header) == Pairing.linkCredential(linkKey))
        #expect(Pairing.linkCredential(playKey) != Pairing.linkCredential(linkKey))

        let play = try appended(requests[0])
        let transport = try appended(requests[1])
        let openedPlay = try #require(InboxClient.open(play, key: Pairing.linkEncryptionKey(playKey), now: now))
        #expect(openedPlay.message
                == .play(PlayPush(tmdbId: 1399, mediaType: .tv, title: "Game of Thrones", season: 1,
                                  episode: 2, sentAt: now, requestID: openedPlay.id)))
        #expect(InboxClient.open(play, key: Pairing.linkEncryptionKey(linkKey), now: now) == nil)
        #expect(InboxClient.open(transport, key: Pairing.linkEncryptionKey(playKey), now: now)?.message
                == .transport(PlaybackTransportPush(action: .pause, tmdbId: 1399, mediaType: .tv,
                                                     season: 1, episode: 2, sentAt: now)))
    }

    @Test("listening probe is typed and keeps the household credential out of the URL")
    func test_inbox_listeningProbe() async throws {
        let key = Data(0..<32)
        let awake = MockHTTPClient().on("/inbox/listening", .json(#"{"listening":true}"#, status: 200))
        #expect(await InboxClient(http: awake, baseURL: base).listening(householdPlayKey: key) == .listening)
        let request = try #require(awake.lastRequest)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.query == nil)
        #expect(request.value(forHTTPHeaderField: DenEdgeLink.header) == Pairing.linkCredential(key))
        #expect(request.httpBody == Data("{}".utf8))

        let asleep = MockHTTPClient().on("/inbox/listening", .json(#"{"listening":false}"#, status: 200))
        #expect(await InboxClient(http: asleep, baseURL: base).listening(householdPlayKey: key) == .notListening)

        for response in [MockHTTPClient.Stub.json(#"{"listening":"yes"}"#, status: 200),
                         .status(404), .failure(URLError(.notConnectedToInternet))] {
            let unknown = MockHTTPClient().on("/inbox/listening", response)
            #expect(await InboxClient(http: unknown, baseURL: base).listening(householdPlayKey: key) == .unavailable)
        }
        let invalid = MockHTTPClient().on("/inbox/listening", .json(#"{"listening":true}"#, status: 200))
        #expect(await InboxClient(http: invalid, baseURL: base)
            .listening(householdPlayKey: Data(repeating: 0, count: 31)) == .unavailable)
        #expect(invalid.requestCount == 0)
    }

    @Test("typed senders reject malformed content and out-of-range transport before the relay")
    func test_inbox_senderRejectsInvalidInputs() async {
        let key = Data(0..<32)
        let mock = MockHTTPClient().on("/inbox/append", .status(200))
        let client = InboxClient(http: mock, baseURL: base)

        #expect(await client.sendWatchlist(
            linkKey: key,
            push: WatchlistPush(tmdbId: 0, mediaType: .movie, title: "No", posterPath: nil, year: nil)) == false)
        #expect(await client.sendWatchlist(
            linkKey: key,
            push: WatchlistPush(tmdbId: 1, mediaType: .person, title: "Person", posterPath: nil, year: nil)) == false)
        #expect(await client.sendPlay(
            householdPlayKey: key,
            push: PlayPush(tmdbId: 1, mediaType: .movie, title: "   ", season: nil, episode: nil)) == false)
        #expect(await client.sendPlay(
            householdPlayKey: key,
            push: PlayPush(tmdbId: 1, mediaType: .tv, title: "Show", season: 1, episode: nil)) == false)
        #expect(await client.sendWatchlist(
            linkKey: key,
            push: WatchlistPush(tmdbId: 1, mediaType: .movie,
                                title: String(repeating: "x", count: 5_000), posterPath: nil, year: nil)) == false)
        #expect(await client.sendTransport(
            householdPlayKey: key,
            push: PlaybackTransportPush(action: .pause, tmdbId: 1, mediaType: .movie,
                                        season: nil, episode: nil, offsetSeconds: 1)) == false)
        for offset in [Double.nan, -600.001, 600.001] {
            #expect(await client.sendTransport(
                householdPlayKey: key,
                push: PlaybackTransportPush(action: .skip, tmdbId: 1, mediaType: .movie,
                                            season: nil, episode: nil, offsetSeconds: offset)) == false)
        }
        #expect(await client.sendTransport(
            householdPlayKey: Data(repeating: 0, count: 31),
            push: PlaybackTransportPush(action: .play, tmdbId: 1, mediaType: .movie,
                                        season: nil, episode: nil)) == false)
        #expect(mock.requestCount == 0)
    }

    @Test("transport accepts both skip bounds and reports relay or network refusal")
    func test_inbox_senderHTTPOutcomesAndSkipBounds() async {
        let key = Data(0..<32)
        let accepted = MockHTTPClient().on("/inbox/append", .status(200))
        let client = InboxClient(http: accepted, baseURL: base)
        for offset in [-600.0, 600.0] {
            #expect(await client.sendTransport(
                householdPlayKey: key,
                push: PlaybackTransportPush(action: .skip, tmdbId: 550, mediaType: .movie,
                                            season: nil, episode: nil, offsetSeconds: offset)))
        }
        #expect(accepted.requestCount == 2)

        let refused = MockHTTPClient().on("/inbox/append", .status(429))
        #expect(await InboxClient(http: refused, baseURL: base).sendTransport(
            householdPlayKey: key,
            push: PlaybackTransportPush(action: .pause, tmdbId: 550, mediaType: .movie,
                                        season: nil, episode: nil)) == false)
        let offline = MockHTTPClient().setFallback(.failure(URLError(.notConnectedToInternet)))
        #expect(await InboxClient(http: offline, baseURL: base).sendWatchlist(
            linkKey: key,
            push: WatchlistPush(tmdbId: 550, mediaType: .movie, title: "Fight Club",
                                posterPath: nil, year: 1999)) == false)
    }

    @Test("decodes a whitelisted apiKey message; drops an unknown service")
    func test_inbox_decodesAPIKey() async {
        let body = #"""
            {"messages":[{"type":"apiKey","service":"omdb","key":"O1"},{"type":"apiKey","service":"doesthedogdie","key":"D1"},{
            "type":"apiKey","service":"simkl","key":"nope"}]}
        """#
        let mock = MockHTTPClient().on("/inbox/drain", .json(body, status: 200))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages == [.apiKey(service: "omdb", key: "O1"), .apiKey(service: "doesthedogdie", key: "D1")])
    }

    @Test("drops malformed entries (public-http addon, person, missing fields)")
    func test_inbox_dropsMalformed() async {
        let body = """
        {"messages":[
          {"type":"addon","manifestUrl":"http://insecure.example/manifest.json"},
          {"type":"watchlist","tmdbId":1,"mediaType":"person","title":"Someone"},
          {"type":"watchlist","mediaType":"movie","title":"No id"},
          {"type":"watchlist","tmdbId":5,"mediaType":"tv","title":"Kept"}
        ]}
        """
        let mock = MockHTTPClient().on("/inbox/drain", .json(body, status: 200))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages == [.watchlist(WatchlistPush(tmdbId: 5, mediaType: .tv, title: "Kept",
                                                      posterPath: nil, year: nil))])
    }

    @Test("decodes a LAN http addon (a local addon the phone synced)")
    func test_inbox_decodesLANHttpAddon() async {
        let body = #"{"messages":[{"type":"addon","manifestUrl":"http://192.168.1.50:8093/manifest.json"}]}"#
        let mock = MockHTTPClient().on("/inbox/drain", .json(body, status: 200))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages == [.addon(URL(string: "http://192.168.1.50:8093/manifest.json")!)])
    }

    @Test("a non-200 drains to [] (never errors on the TV)")
    func test_inbox_missIsEmpty() async {
        let mock = MockHTTPClient().on("/inbox/drain", .status(410))
        let messages = await InboxClient(http: mock, baseURL: base).drain(inboxKey: "abc123def456")
        #expect(messages.isEmpty)
    }
}
