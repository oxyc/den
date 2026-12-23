import Foundation
import Testing
@testable import DenKit

/// V2-10 — proves the 6-char code logins (Jellyfin Quick Connect + Plex PIN/link).
@Suite("Quick Connect (V2-10)")
struct QuickConnectTests {
    @Test("Jellyfin Quick Connect: initiate → authenticated → exchange for a token (AC1)")
    func test_jellyfin_quickConnect() async throws {
        let mock = MockHTTPClient()
            .on("/QuickConnect/Initiate", .json(#"{"Secret":"sec","Code":"123456"}"#))
            .on("/QuickConnect/Connect", .json(#"{"Authenticated":true}"#))
            .on("/Users/AuthenticateWithQuickConnect", .ok(try Fixtures.data("jellyfin/auth.json")))
        let client = JellyfinClient(httpClient: mock, serverURL: URL(string: "https://jelly.example")!)
        let qc = try await client.quickConnectInitiate()
        #expect(qc.code == "123456")
        #expect(try await client.quickConnectAuthenticated(secret: qc.secret))
        let session = try await client.authenticateWithQuickConnect(secret: qc.secret)
        #expect(session.accessToken == "jellytoken456")
    }

    @Test("Plex PIN: request a pin → poll returns the auth token once linked (AC2)")
    func test_plex_pinLink() async throws {
        let mock = MockHTTPClient()
            .on("/pins/42", .json(#"{"id":42,"code":"WXYZ","authToken":"plextok"}"#))
            .on("/pins", .json(#"{"id":42,"code":"WXYZ","authToken":null}"#))
        let auth = PlexAuth(http: mock, base: URL(string: "https://plex.tv/api/v2")!)
        let pin = try await auth.requestPIN(clientID: "cid")
        #expect(pin.code == "WXYZ")
        #expect(try await auth.pollPIN(id: pin.id, clientID: "cid") == "plextok")
    }

    @Test("Plex PIN poll returns nil while still pending")
    func test_plex_pinPending() async throws {
        let mock = MockHTTPClient().on("/pins/7", .json(#"{"id":7,"code":"AB","authToken":null}"#))
        let auth = PlexAuth(http: mock, base: URL(string: "https://plex.tv/api/v2")!)
        #expect(try await auth.pollPIN(id: 7, clientID: "c") == nil)
    }

    @Test("Plex PIN reports denial instead of treating it as pending")
    func plexDenied() async {
        let mock = MockHTTPClient().on("/pins/7", .status(401))
        let auth = PlexAuth(http: mock, base: URL(string: "https://plex.tv/api/v2")!)
        await #expect(throws: PlexAuth.PlexAuthError.denied) {
            try await auth.pollPIN(id: 7, clientID: "c")
        }
    }

    @Test("Plex PIN reports a malformed poll instead of timing out")
    func plexMalformedPoll() async {
        let mock = MockHTTPClient().on("/pins/7", .json("{}"))
        let auth = PlexAuth(http: mock, base: URL(string: "https://plex.tv/api/v2")!)
        await #expect(throws: PlexAuth.PlexAuthError.badResponse) {
            try await auth.pollPIN(id: 7, clientID: "c")
        }
    }
}
