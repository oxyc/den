import Foundation
import Testing
@testable import DenKit

@Suite("Neutral Hearth playback control")
struct HearthPlaybackControlTests {
    private let base = URL(string: "http://192.168.1.10:8080/den/config/")!

    private var source: HearthPlaybackSource {
        HearthPlaybackSource(baseURL: base, contentRef: "content-opaque", sourceOptionID: "source-one")!
    }

    private var ready: String {
        #"""
        {"allowedActions":["close","renew","replace","select_tracks"],"availability":"ready",
        "continuityId":"continuity-one","delivery":{"expiresAt":1893456000000,"kind":"lan",
        "url":"https://media.example/one.mkv"},"jobId":"job-one","preparationHandle":"preparation-one",
        "progress":{"percent":100},"receiptId":"receipt-one","sessionId":"session-one","tracks":{
        "audio":[{"handle":"audio-en","label":"English","language":"en"}],"selection":{
        "audio":{"active":"audio-en","fallback":false,"requested":"automatic"},
        "subtitle":{"active":"sub-es","fallback":false,"requested":"sub-es"}},"subtitles":[{
        "delivery":{"kind":"sidecar","format":"vtt","expiresAt":1893456000000,
        "url":"https://media.example/sub-es.vtt"},"handle":"sub-es","label":"Español","language":"es"}]},"v":1}
        """#
    }

    private func configured(_ session: String? = nil) -> MockHTTPClient {
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
        if let session { mock.on("/playback/sessions", .json(session)) }
        return mock
    }

    @Test("shared source and content locators remain opaque Unicode")
    func opaqueLocators() throws {
        let source = try #require(HearthPlaybackSource(
            baseURL: base, contentRef: "contenido-🎞️", sourceOptionID: "fuente-ñ"
        ))
        #expect(source.contentRef == "contenido-🎞️")
        #expect(source.sourceOptionID == "fuente-ñ")
    }

    @Test("start sends the native cutover headers and opaque explicit selection")
    func start() async throws {
        let mock = configured(ready)
        let client = HearthPlaybackClient(
            http: mock, baseURL: base, product: .appleMobile, interfaceLocale: "es-UY"
        )
        _ = try await client.capabilities()
        let value = try await client.start(
            source: source, strategy: .explicit(sourceOptionID: source.sourceOptionID),
            continuityID: "continuity-one", delivery: .lan, requestID: "request-one"
        )

        #expect(value.sessionID == "session-one")
        #expect(value.receiptID == "receipt-one")
        #expect(value.tracks?.audio.first?.handle == "audio-en")
        #expect(value.tracks?.subtitles.first?.handle == "sub-es")
        let request = try #require(mock.allRequests.last)
        #expect(request.value(forHTTPHeaderField: "x-den-playback-sessions") == "1")
        #expect(request.value(forHTTPHeaderField: "x-den-client") == "apple-mobile")
        #expect(request.value(forHTTPHeaderField: "x-den-client-version") == "1534")
        #expect(request.value(forHTTPHeaderField: "x-den-interface-locale") == "es-UY")
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let selection = try #require(json["selection"] as? [String: String])
        #expect(selection == ["mode": "explicit", "sourceOptionId": "source-one"])
        #expect(json["contentRef"] as? String == "content-opaque")
        #expect(json["continuityId"] as? String == "continuity-one")
    }

    @Test("one controller preserves session identity across renew, replacement, tracks and close")
    func lifecycle() async throws {
        let replacement = HearthPlaybackSource(
            baseURL: base, contentRef: "content-opaque", sourceOptionID: "source-two"
        )!
        let mock = MockHTTPClient()
            .on("/playback/sessions/session-one/renew", .json(ready))
            .on("/playback/sessions/session-one/replace", .json(ready))
            .on("/playback/sessions/session-one/tracks", .json(ready))
            .on("/playback/sessions/session-one/close", .json(
                #"{"closed":true,"sessionId":"session-one","v":1}"#
            ))
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions", .json(ready))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )

        _ = try await controller.open(source, strategy: .automatic)
        _ = try await controller.open(source, strategy: .automatic, renewing: true)
        _ = try await controller.open(replacement, strategy: .explicit(sourceOptionID: "source-two"))
        _ = try await controller.select(audio: "audio-en", subtitle: "sub-es")
        await controller.close()

        #expect(mock.requestedURLs.map { URL(string: $0)?.path ?? "" } == [
            "/den/config/playback/capabilities",
            "/den/config/playback/sessions",
            "/den/config/playback/sessions/session-one/renew",
            "/den/config/playback/sessions/session-one/replace",
            "/den/config/playback/sessions/session-one/tracks",
            "/den/config/playback/sessions/session-one/close",
        ])
        #expect(await controller.representation == nil)
    }

    @Test("replacement preserves requested subtitle intent while activating an available fallback")
    func replacementTrackFallback() async throws {
        let replacement = #"""
        {"allowedActions":["close","select_tracks"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"https://media.example/two.mkv"},
        "sessionId":"session-one","tracks":{"audio":[{"handle":"audio-en","label":"English",
        "language":"en"}],"selection":{"audio":{"active":"audio-en","fallback":false,
        "requested":"automatic"},"subtitle":{"active":"sub-en","fallback":true,
        "requested":"sub-es"}},"subtitles":[{"delivery":{"kind":"embedded"},"handle":"sub-en",
        "label":"English","language":"en"}]},"v":1}
        """#
        let next = HearthPlaybackSource(
            baseURL: base, contentRef: "content-opaque", sourceOptionID: "source-two"
        )!
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions/session-one/replace", .json(replacement))
            .on("/playback/sessions", .json(ready))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )

        _ = try await controller.open(source, strategy: .automatic)
        _ = try await controller.open(next, strategy: .explicit(sourceOptionID: "source-two"))

        let tracks = try #require(await controller.representation?.tracks)
        #expect(tracks.subtitleSelection.requested == "sub-es")
        #expect(tracks.subtitleSelection.active == "sub-en")
        #expect(tracks.subtitleSelection.fallback)
        #expect(tracks.subtitles.map(\.handle) == ["sub-en"])
    }

    @Test("a preparing session refreshes by replaying its original start idempotency key")
    func refresh() async throws {
        let preparing = #"{"allowedActions":["close"],"availability":"preparing","sessionId":"session-one","v":1}"#
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .onSequence("/playback/sessions", [.json(preparing), .json(ready)])
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )

        _ = try await controller.open(source, strategy: .automatic, continuityID: "continuity-one")
        let refreshed = try await controller.refresh()

        guard case .delivery = refreshed else {
            Issue.record("the replayed start should expose the ready delivery")
            return
        }
        let starts = mock.allRequests.filter { $0.url?.path.hasSuffix("/playback/sessions") == true }
        #expect(starts.count == 2)
        let ids = try starts.map { request in
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return try #require(json["requestId"] as? String)
        }
        #expect(ids[0] == ids[1])
    }

    @Test("source and service failure scope remain structured and display text stays opaque")
    func failure() async throws {
        let body = #"""
        {"allowedActions":["close"],"availability":"failed","failure":{"code":"service_unavailable",
        "displayText":"Provider-shaped words are presentation only.","retryAt":1893456000000,
        "scope":"service"},"sessionId":"session-one","v":1}
        """#
        let client = HearthPlaybackClient(
            http: configured(body), baseURL: base, product: .appleTV, interfaceLocale: "en-US"
        )
        let value = try await client.start(source: source, strategy: .automatic, delivery: .lan)
        #expect(value.failure?.scope == .service)
        #expect(value.failure?.code == .serviceUnavailable)
        #expect(value.failure?.displayText == "Provider-shaped words are presentation only.")
        #expect(!value.allowedActions.contains(.replace))
    }

    @Test("426 and a higher advertised native minimum stop before playback")
    func updateRequired() async throws {
        let refusal = #"""
        {"action":"update_required","displayText":"Update Den to play this title.",
        "error":"minimum_client_version","minimumClientVersion":1534,"playbackSessions":1,"v":1}
        """#
        let refused = MockHTTPClient().on("/playback/capabilities", .json(refusal, status: 426))
        let refusedClient = HearthPlaybackClient(
            http: refused, baseURL: base, product: .appleTV, interfaceLocale: "en-US"
        )
        await #expect(throws: HearthPlaybackClientError.updateRequired("Update Den to play this title.")) {
            try await refusedClient.capabilities()
        }

        let higherMinimum = HearthPlaybackClient.clientBuild + 1
        let advertised = MockHTTPClient().on(
            "/playback/capabilities",
            .json(#"{"minimumClientVersion":\#(higherMinimum),"playbackSessions":1,"v":1}"#)
        )
        let advertisedClient = HearthPlaybackClient(
            http: advertised, baseURL: base, product: .appleTV, interfaceLocale: "en-US"
        )
        await #expect(throws: HearthPlaybackClientError.updateRequired("Update Required")) {
            try await advertisedClient.capabilities()
        }
        #expect(advertised.requestCount == 1)
    }

    @Test("LAN http media and relative sidecar URLs are accepted while public http is rejected")
    func lanHTTPDeliveryAndRelativeSidecar() async throws {
        let lanBody = #"""
        {"allowedActions":["close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/stream.mkv"},
        "sessionId":"session-lan","tracks":{"audio":[],"selection":{
        "audio":{"active":null,"fallback":false,"requested":"automatic"},
        "subtitle":{"active":"sub-sv","fallback":false,"requested":"sub-sv"}},
        "subtitles":[{"delivery":{"expiresAt":1893456000000,"format":"vtt","kind":"sidecar",
        "url":"http://192.168.1.10:8080/sub/sv.vtt"},"handle":"sub-sv","label":"Swedish","language":"sv"}]},"v":1}
        """#
        let lanClient = HearthPlaybackClient(
            http: configured(lanBody), baseURL: base, product: .appleTV, interfaceLocale: "en-US"
        )
        let lanValue = try await lanClient.start(source: source, strategy: .automatic, delivery: .lan)
        #expect(lanValue.delivery?.url.absoluteString == "http://192.168.1.10:8080/media/stream.mkv")
        if case .sidecar(let url, _, _)? = lanValue.tracks?.subtitles.first?.delivery {
            #expect(url.absoluteString == "http://192.168.1.10:8080/sub/sv.vtt")
        } else {
            Issue.record("expected LAN sidecar subtitle URL")
        }

        let publicHTTP = lanBody.replacingOccurrences(of: "/media/stream.mkv", with: "http://media.example/stream.mkv")
        let badClient = HearthPlaybackClient(
            http: configured(publicHTTP), baseURL: base, product: .appleTV, interfaceLocale: "en-US"
        )
        await #expect(throws: HearthPlaybackClientError.malformedResponse) {
            try await badClient.start(source: source, strategy: .automatic, delivery: .remote)
        }
    }

    @Test("opening a different source without replace starts a fresh session and refresh replays replace")
    func controllerFreshSessionWithoutReplaceAndRefreshReplaysReplace() async throws {
        let second = try #require(
            HearthPlaybackSource(baseURL: base, contentRef: source.contentRef, sourceOptionID: "opt-two")
        )
        let noReplace = #"""
        {"allowedActions":["close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/one.mkv"},
        "sessionId":"session-1","v":1}
        """#
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions", .json(noReplace))
            .on("/playback/sessions/session-1/close", .json(#"{"closed":true,"sessionId":"session-1","v":1}"#))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )
        _ = try await controller.open(source, strategy: .explicit(sourceOptionID: source.sourceOptionID))
        _ = try await controller.open(second, strategy: .explicit(sourceOptionID: second.sourceOptionID))
        let starts = mock.allRequests.filter { $0.url?.path.hasSuffix("/playback/sessions") == true }
        #expect(starts.count == 2)
        let closes = mock.allRequests.filter { $0.url?.path.hasSuffix("/playback/sessions/session-1/close") == true }
        #expect(closes.count == 1)

        let replaceable = #"""
        {"allowedActions":["replace","close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/one.mkv"},
        "sessionId":"session-2","v":1}
        """#
        let replacing = #"""
        {"allowedActions":["close"],"availability":"preparing",
        "progress":{"displayText":"Preparing replacement","percent":25},"sessionId":"session-2","v":1}
        """#
        let replaceMock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions", .json(replaceable))
            .on("/playback/sessions/session-2/replace", .json(replacing))
        let replaceController = HearthPlaybackSessionController(
            http: replaceMock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )
        _ = try await replaceController.open(source, strategy: .explicit(sourceOptionID: source.sourceOptionID))
        _ = try await replaceController.open(second, strategy: .explicit(sourceOptionID: second.sourceOptionID))
        _ = try await replaceController.refresh()
        let replaces = replaceMock.allRequests.filter { $0.url?.path.hasSuffix("/replace") == true }
        #expect(replaces.count == 2)
        let replaceIDs = try replaces.map { request in
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return try #require(json["requestId"] as? String)
        }
        #expect(replaceIDs[0] == replaceIDs[1])
    }

    @Test("refresh replays retry with its original requestId")
    func refreshReplaysRetryWithOriginalRequestID() async throws {
        let base = try #require(URL(string: "http://192.168.1.40:8080"))
        let source = try #require(HearthPlaybackSource(
            baseURL: base, contentRef: "tmdb:movie:550", sourceOptionID: "option-a"
        ))
        let retryFailed = #"""
        {"allowedActions":["retry","close"],"availability":"unavailable",
        "failure":{"code":"temporary","displayText":"Temporary error","scope":"source"},
        "sessionId":"session-r","v":1}
        """#
        let retrying = #"""
        {"allowedActions":["close"],"availability":"preparing",
        "progress":{"displayText":"Retrying","percent":10},"sessionId":"session-r","v":1}
        """#
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions", .json(retryFailed))
            .on("/playback/sessions/session-r/retry", .json(retrying))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )
        _ = try await controller.open(source, strategy: .explicit(sourceOptionID: source.sourceOptionID))
        _ = try await controller.retry()
        _ = try await controller.refresh()
        let ids = try requestIDs(in: mock.allRequests.filter { $0.url?.path.hasSuffix("/retry") == true })
        #expect(ids.count == 2)
        #expect(ids[0] == ids[1])
    }

    @Test("refresh replays renew with its original requestId")
    func refreshReplaysRenewWithOriginalRequestID() async throws {
        let base = try #require(URL(string: "http://192.168.1.40:8080"))
        let source = try #require(HearthPlaybackSource(
            baseURL: base, contentRef: "tmdb:movie:550", sourceOptionID: "option-a"
        ))
        let ready = #"""
        {"allowedActions":["renew","select_tracks","close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/one.mkv"},
        "sessionId":"session-n","v":1}
        """#
        let renewing = #"""
        {"allowedActions":["close"],"availability":"preparing",
        "progress":{"displayText":"Refreshing link","percent":50},"sessionId":"session-n","v":1}
        """#
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions", .json(ready))
            .on("/playback/sessions/session-n/tracks", .json(ready))
            .on("/playback/sessions/session-n/renew", .json(renewing))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )
        _ = try await controller.open(source, strategy: .explicit(sourceOptionID: source.sourceOptionID))
        _ = try await controller.select(subtitle: "sub-en")
        _ = try await controller.open(
            source, strategy: .explicit(sourceOptionID: source.sourceOptionID), renewing: true
        )
        _ = try await controller.refresh()
        let ids = try requestIDs(in: mock.allRequests.filter { $0.url?.path.hasSuffix("/renew") == true })
        #expect(ids.count == 2)
        #expect(ids[0] == ids[1])
    }

    private func requestIDs(in requests: [URLRequest]) throws -> [String] {
        try requests.map { request in
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return try #require(json["requestId"] as? String)
        }
    }
}
