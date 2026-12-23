import Foundation
import Testing
@testable import DenKit

@Suite("JellyfinClient")
struct JellyfinTests {
    private let server = URL(string: "https://jelly.example")!
    private func client(_ mock: MockHTTPClient) -> JellyfinClient {
        JellyfinClient(httpClient: mock, serverURL: server)
    }
    private func session() -> JellyfinSession {
        JellyfinSession(serverURL: server, userID: "abc123userid", accessToken: "jellytoken456")
    }

    @Test("authenticate decodes the session + sends auth header and Pw")
    func test_authenticate() async throws {
        let mock = MockHTTPClient().on("/Users/AuthenticateByName", .ok(try Fixtures.data("jellyfin/auth.json")))
        let result = try await client(mock).authenticate(username: "den", password: "secret")
        #expect(result.userID == "abc123userid")
        #expect(result.accessToken == "jellytoken456")
        let request = try #require(mock.lastRequest)
        #expect(request.value(forHTTPHeaderField: "X-Emby-Authorization")?.contains("Den") == true)
        let body = try #require(request.httpBody)
        #expect(String(decoding: body, as: UTF8.self).contains("\"Pw\":\"secret\""))
    }

    @Test("search decodes items + maps container/codec")
    func test_search() async throws {
        let mock = MockHTTPClient().on("/Items", .ok(try Fixtures.data("jellyfin/items.json")))
        let items = try await client(mock).search(term: "fight", year: 1999, session: session())
        #expect(items.count == 2)
        #expect(items[0].name == "Fight Club")
        #expect(items[0].container == .mkv)
        #expect(items[0].videoCodec == .hevc)
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("searchTerm=fight"))
        #expect(url.contains("years=1999"))
    }

    @Test("stream URL is a static direct-play link with the token")
    func test_streamURL() {
        let url = client(MockHTTPClient()).streamURL(itemID: "item1", session: session())
        #expect(url.absoluteString.contains("/Videos/item1/stream"))
        #expect(url.absoluteString.contains("static=true"))
        #expect(url.absoluteString.contains("api_key=jellytoken456"))
    }

    @Test("candidate routes an MKV item to the universal engine")
    func test_candidate() async throws {
        let mock = MockHTTPClient().on("/Items", .ok(try Fixtures.data("jellyfin/items.json")))
        let items = try await client(mock).search(term: "fight", session: session())
        let candidate = client(mock).candidate(for: items[0], session: session())
        #expect(candidate.origin == .jellyfin)
        #expect(candidate.isLocalLibrary)
        #expect(candidate.engine == .universal)   // mkv
    }

    @Test("error mapping", arguments: zip([401, 404, 500], [
        JellyfinError.unauthorized, .http(404), .http(500)]))
    func test_errors(status: Int, expected: JellyfinError) async throws {
        let mock = MockHTTPClient().on("/Items", .status(status))
        await #expect(throws: expected) {
            _ = try await client(mock).search(term: "x", session: session())
        }
    }

    @Test("malformed payload → decoding error")
    func test_malformed() async throws {
        let mock = MockHTTPClient().on("/Users/AuthenticateByName", .json("{ nope"))
        await #expect(throws: JellyfinError.self) {
            _ = try await client(mock).authenticate(username: "a", password: "b")
        }
    }
}
