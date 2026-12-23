import Foundation
import Testing
@testable import DenKit

/// M2-08 — proves the Settings "Connect" action really authenticates (the button used to be
/// `{ }`). Drives the real Jellyfin/Plex auth path against a mock server.
@Suite("ServerConnector (M2-08)")
struct ServerConnectorTests {
    private let url = URL(string: "https://jelly.example")!

    @Test("valid Jellyfin credentials connect → ConnectedServer with token (AC1)")
    func test_addServer_jellyfinConnects() async throws {
        let mock = MockHTTPClient().on("/Users/AuthenticateByName", .ok(try Fixtures.data("jellyfin/auth.json")))
        let server = try await ServerConnector(http: mock).connectJellyfin(url: url, username: "den", password: "secret")
        #expect(server.kind == .jellyfin)
        #expect(server.token == "jellytoken456")
        #expect(server.userID == "abc123userid")
        #expect(server.url == url)
    }

    @Test("bad Jellyfin credentials throw (AC2)")
    func test_addServer_badCredsError() async {
        let mock = MockHTTPClient().on("/Users/AuthenticateByName", .status(401))
        await #expect(throws: (any Error).self) {
            _ = try await ServerConnector(http: mock).connectJellyfin(url: url, username: "den", password: "wrong")
        }
    }

    @Test("a valid Plex token connects (probe succeeds)")
    func test_addServer_plexConnects() async throws {
        let mock = MockHTTPClient().on("/library/sections", .json("{\"MediaContainer\":{\"Metadata\":[]}}"))
            .setFallback(.json("{\"MediaContainer\":{\"Metadata\":[]}}"))
        let server = try await ServerConnector(http: mock).connectPlex(url: url, token: "plextoken")
        #expect(server.kind == .plex)
        #expect(server.token == "plextoken")
    }

    @Test("a Jellyfin server connected elsewhere checks out with a working token, and not without a user or with a bad token")
    func test_checkJellyfin() async throws {
        let ok = MockHTTPClient().on("/Items", .json("{\"Items\":[]}"))
        try await ServerConnector(http: ok).check(ConnectedServer(kind: .jellyfin, url: url, userID: "u1", token: "tok"))
        await #expect(throws: (any Error).self) {
            try await ServerConnector(http: ok).check(ConnectedServer(kind: .jellyfin, url: url, userID: nil, token: "tok"))
        }
        let refused = MockHTTPClient().setFallback(.status(401))
        await #expect(throws: (any Error).self) {
            try await ServerConnector(http: refused).check(ConnectedServer(kind: .jellyfin, url: url, userID: "u1", token: "bad"))
        }
    }

    @Test("a Plex server connected elsewhere is checked with its token")
    func test_checkPlex() async throws {
        let ok = MockHTTPClient().setFallback(.json("{\"MediaContainer\":{\"Metadata\":[]}}"))
        try await ServerConnector(http: ok).check(ConnectedServer(kind: .plex, url: url, userID: nil, token: "plextoken"))
        await #expect(throws: (any Error).self) {
            try await ServerConnector(http: MockHTTPClient().setFallback(.status(401)))
                .check(ConnectedServer(kind: .plex, url: url, userID: nil, token: "bad"))
        }
    }

    @Test("a bad Plex token throws")
    func test_addServer_plexBadToken() async {
        let mock = MockHTTPClient().setFallback(.status(401))
        await #expect(throws: (any Error).self) {
            _ = try await ServerConnector(http: mock).connectPlex(url: url, token: "bad")
        }
    }
}
