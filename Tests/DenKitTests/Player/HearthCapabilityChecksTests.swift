import Foundation
import Testing
@testable import DenKit

@Suite("Hearth capability checks")
struct HearthCapabilityChecksTests {
    private let base = URL(string: "http://192.168.1.10:8080/den/config/")!

    @Test("a host's capabilities are asked once, not before every session start, and the old session closes first")
    func capabilitiesAskedOncePerHost() async throws {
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
        let first = try #require(
            HearthPlaybackSource(baseURL: base, contentRef: "content-opaque", sourceOptionID: "source-one")
        )
        let second = try #require(
            HearthPlaybackSource(baseURL: base, contentRef: "content-two", sourceOptionID: "opt-two")
        )
        _ = try await controller.open(first, strategy: .automatic)
        _ = try await controller.open(second, strategy: .automatic)
        await controller.close()
        _ = try await controller.open(first, strategy: .automatic)

        #expect(mock.requestedURLs.map { URL(string: $0)?.path ?? "" } == [
            "/den/config/playback/capabilities",
            "/den/config/playback/sessions",
            "/den/config/playback/sessions/session-1/close",
            "/den/config/playback/sessions",
            "/den/config/playback/sessions/session-1/close",
            "/den/config/playback/sessions",
        ])

        // A later player built on the same checks (the apps share one for the process) asks nothing more.
        let checks = HearthCapabilityChecks()
        for _ in 0..<2 {
            let player = HearthPlaybackSessionController(
                http: mock, product: .appleTV, interfaceLocale: "en-US", delivery: .lan, capabilityChecks: checks
            )
            _ = try await player.open(first, strategy: .automatic)
        }
        #expect(mock.requestedURLs.filter { $0.hasSuffix("/playback/capabilities") }.count == 2)
    }
}
