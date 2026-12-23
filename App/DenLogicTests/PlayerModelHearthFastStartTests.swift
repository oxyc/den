@testable import Den
import DenKit
import Foundation
import Synchronization
import Testing

@Suite("PlayerModel Hearth fast start and fallback")
@MainActor
struct PlayerModelHearthFastStartTests {
    @Test("not_found source failure marks dead, skips retry, and replaces immediately with startAt")
    func notFoundSkipsRetryMarksDeadAndForwardsStartAt() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let urlA = try #require(URL(string: "https://hearth.invalid/option/opt-dead"))
        let urlB = try #require(URL(string: "https://hearth.invalid/option/opt-good"))
        let sourceA = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tv:33043892:2:7", sourceOptionID: "opt-dead"
        ))
        let sourceB = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tv:33043892:2:7", sourceOptionID: "opt-good"
        ))
        let http = FastStartHearthHTTP(failureCode: "not_found")
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )
        let stub = StubBackend(kind: .universal)
        nonisolated(unsafe) var dead: [URL] = []
        let model = PlayerModel(
            candidates: [urlA, urlB],
            startAt: 417,
            hearthPlaybackSources: [urlA: sourceA, urlB: sourceB],
            hearthPlayback: controller,
            onDeadStream: { dead.append($0) },
            makeBackend: { _ in stub }
        )

        await model.start()
        defer { model.stop() }

        #expect(dead == [urlA])
        #expect(http.paths.contains("/playback/sessions/session-tv-1/retry") == false)
        #expect(http.paths.contains("/playback/sessions/session-tv-1/replace"))
        #expect(http.startAts["/playback/sessions"] == 417)
        #expect(http.startAts["/playback/sessions/session-tv-1/replace"] == 417)
        #expect(stub.loadedURLs == [URL(string: "http://192.168.1.40:8080/media/good.m3u8")!])
    }

    @Test("transient source failure with a ready fallback replaces immediately without retrying")
    func transientSourceFailurePrefersImmediateFallbackOverRetry() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let urlA = try #require(URL(string: "https://hearth.invalid/option/opt-dead"))
        let urlB = try #require(URL(string: "https://hearth.invalid/option/opt-good"))
        let sourceA = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tv:33043892:2:7", sourceOptionID: "opt-dead"
        ))
        let sourceB = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tv:33043892:2:7", sourceOptionID: "opt-good"
        ))
        let http = FastStartHearthHTTP(failureCode: "temporarily_unavailable")
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )
        let stub = StubBackend(kind: .universal)
        nonisolated(unsafe) var dead: [URL] = []
        let model = PlayerModel(
            candidates: [urlA, urlB],
            startAt: 0,
            hearthPlaybackSources: [urlA: sourceA, urlB: sourceB],
            hearthPlayback: controller,
            onDeadStream: { dead.append($0) },
            makeBackend: { _ in stub }
        )

        await model.start()
        defer { model.stop() }

        #expect(dead.isEmpty)
        #expect(http.paths.contains("/playback/sessions/session-tv-1/retry") == false)
        #expect(http.paths.contains("/playback/sessions/session-tv-1/replace"))
        #expect(http.startAts["/playback/sessions"] == nil)
        #expect(stub.loadedURLs == [URL(string: "http://192.168.1.40:8080/media/good.m3u8")!])
    }

    @Test("direct native delivery leaves hearthTracks nil and renews once on 403 open refusal without condemning")
    func directNativeDeliveryLeavesTracksLocalAndRenewsOn403() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let urlA = try #require(URL(string: "https://hearth.invalid/option/opt-direct"))
        let sourceA = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tv:33043892:2:7", sourceOptionID: "opt-direct"
        ))
        let http = DirectNativeRenewHTTP()
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )
        let stub = StubBackend(kind: .universal)
        stub.loadResults = [false, true]
        stub.reportedFailure = PlaybackFailure(kind: "sourceRefused", code: 403)
        nonisolated(unsafe) var dead: [URL] = []
        let model = PlayerModel(
            candidates: [urlA],
            startAt: 417,
            hearthPlaybackSources: [urlA: sourceA],
            hearthPlayback: controller,
            onDeadStream: { dead.append($0) },
            makeBackend: { _ in stub }
        )

        await model.start()
        defer { model.stop() }

        #expect(dead.isEmpty)
        #expect(model.hearthTracks == nil)
        #expect(http.paths.contains("/playback/sessions/session-direct-1/renew"))
        #expect(stub.loadedURLs == [
            URL(string: "https://cdn.example/expired.mkv")!,
            URL(string: "https://cdn.example/fresh.mkv")!,
        ])
    }
}

private final class DirectNativeRenewHTTP: HTTPClient, @unchecked Sendable {
    private let recorded = Mutex<[String]>([])
    var paths: [String] { recorded.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        recorded.withLock { $0.append(url.path) }
        let body: String
        switch url.path {
        case "/playback/capabilities":
            body = #"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#
        case "/playback/sessions":
            body = #"""
            {"allowedActions":["close","renew","replace"],"availability":"ready",
            "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"https://cdn.example/expired.mkv"},
            "sessionId":"session-direct-1",
            "tracks":{"audio":[],"selection":{"audio":{"active":null,"fallback":false,"requested":"automatic"},
            "subtitle":{"active":null,"fallback":false,"requested":"off"}},"subtitles":[]},"v":1}
            """#
        case "/playback/sessions/session-direct-1/renew":
            body = #"""
            {"allowedActions":["close","renew","replace"],"availability":"ready",
            "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"https://cdn.example/fresh.mkv"},
            "sessionId":"session-direct-1",
            "tracks":{"audio":[],"selection":{"audio":{"active":null,"fallback":false,"requested":"automatic"},
            "subtitle":{"active":null,"fallback":false,"requested":"off"}},"subtitles":[]},"v":1}
            """#
        default:
            body = #"{"closed":true,"sessionId":"session-direct-1","v":1}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (Data(body.utf8), response)
    }
}

private final class FastStartHearthHTTP: HTTPClient, @unchecked Sendable {
    let failureCode: String
    private let state = Mutex<([String], [String: Double])>(([], [:]))
    var paths: [String] { state.withLock(\.0) }
    var startAts: [String: Double] { state.withLock(\.1) }

    init(failureCode: String) { self.failureCode = failureCode }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let json = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let startAt = json?["startAt"] as? Double
        state.withLock {
            $0.0.append(url.path)
            if let startAt { $0.1[url.path] = startAt }
        }
        let body: String
        switch url.path {
        case "/playback/capabilities":
            body = #"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#
        case "/playback/sessions":
            body = #"""
            {"allowedActions":["close","replace","retry"],"availability":"unavailable",
            "failure":{"code":"\#(failureCode)","displayText":"This source is unavailable.","scope":"source"},
            "sessionId":"session-tv-1","v":1}
            """#
        case "/playback/sessions/session-tv-1/replace":
            body = #"""
            {"allowedActions":["close"],"availability":"ready",
            "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/good.m3u8"},
            "sessionId":"session-tv-1","v":1}
            """#
        default:
            body = #"{"closed":true,"sessionId":"session-tv-1","v":1}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (Data(body.utf8), response)
    }
}
