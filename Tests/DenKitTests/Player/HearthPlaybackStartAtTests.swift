import Foundation
import Testing
@testable import DenKit

@Suite("Hearth playback startAt forwarding")
struct HearthPlaybackStartAtTests {
    private let base = URL(string: "http://192.168.1.10:8080/den/config/")!

    private var ready: String {
        #"""
        {"allowedActions":["close","renew","replace","select_tracks"],"availability":"ready",
        "continuityId":"continuity-one","delivery":{"expiresAt":1893456000000,"kind":"lan",
        "url":"https://media.example/one.mkv"},"sessionId":"session-one","v":1}
        """#
    }

    @Test("controller forwards positive startAt on start, renew, replace, and tracks and omits non-positive values")
    func startAtForwarding() async throws {
        let source = try #require(HearthPlaybackSource(
            baseURL: base, contentRef: "content-opaque", sourceOptionID: "source-one"
        ))
        let replacement = try #require(HearthPlaybackSource(
            baseURL: base, contentRef: "content-opaque", sourceOptionID: "source-two"
        ))
        let mock = MockHTTPClient()
            .on("/playback/capabilities", .json(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#))
            .on("/playback/sessions", .json(ready))
            .on("/playback/sessions/session-one/renew", .json(ready))
            .on("/playback/sessions/session-one/replace", .json(ready))
            .on("/playback/sessions/session-one/tracks", .json(ready))
            .on("/playback/sessions/session-one/close", .json(#"{"closed":true,"sessionId":"session-one","v":1}"#))
        let controller = HearthPlaybackSessionController(
            http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan
        )

        _ = try await controller.open(source, strategy: .automatic, startAt: 417.5)
        _ = try await controller.open(source, strategy: .automatic, startAt: 620, renewing: true)
        _ = try await controller.open(replacement, strategy: .explicit(sourceOptionID: "source-two"), startAt: 500)
        _ = try await controller.select(audio: "audio-en", subtitle: "sub-es", startAt: 740)
        _ = try await controller.open(replacement, strategy: .explicit(sourceOptionID: "source-two"),
                                      startAt: 0, renewing: true)
        await controller.close()

        let bodies = try mock.allRequests.compactMap { request -> (String, [String: Any])? in
            guard let path = request.url?.path, let body = request.httpBody,
                  let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
            return (path, json)
        }
        #expect(bodies[0].1["startAt"] as? Double == 417.5)
        #expect(bodies[1].1["startAt"] as? Double == 620)
        #expect(bodies[2].1["startAt"] as? Double == 500)
        #expect(bodies[3].1["startAt"] as? Double == 740)
        #expect(bodies[4].1["startAt"] == nil)
    }
}
