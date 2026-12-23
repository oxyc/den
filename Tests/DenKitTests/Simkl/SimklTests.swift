import Foundation
import Testing
@testable import DenKit

@Suite("SimklClient (TRACK-01)")
struct SimklClientTests {
    @Test("requestPin decodes the user code + verification url and sends the api key")
    func test_requestPin() async throws {
        let mock = MockHTTPClient().on("/oauth/pin", .json(
            #"{"result":"OK","user_code":"AB12","verification_url":"https://simkl.com/pin","expires_in":900,"interval":5}"#))
        let pin = try await SimklClient(httpClient: mock, clientID: "cid").requestPin()
        #expect(pin.userCode == "AB12")
        #expect(pin.verificationURL == "https://simkl.com/pin")
        let req = try #require(mock.lastRequest)
        #expect(req.url?.absoluteString.contains("client_id=cid") == true)
        #expect(req.value(forHTTPHeaderField: "simkl-api-key") == "cid")
    }

    @Test("pollToken maps authorized / pending / slow-down")
    func test_pollToken() async {
        func status(_ body: String) async -> SimklAuthStatus {
            await SimklClient(httpClient: MockHTTPClient().on("/oauth/pin/", .json(body)), clientID: "c")
                .pollToken(userCode: "AB12")
        }
        #expect(await status(#"{"result":"OK","access_token":"T0K"}"#) == .authorized("T0K"))
        #expect(await status(#"{"result":"KO","message":"Authorization pending"}"#) == .pending)
        #expect(await status(#"{"result":"KO","message":"Slow down"}"#) == .slowDown)
    }

    @Test("account id reads SIMKL's documented account object")
    func testAccountID() async throws {
        let mock = MockHTTPClient().on("/users/settings", .json(#"""
        {"user":{"name":"Viewer"},"account":{"id":12345,"timezone":"Etc/UTC","type":"free"}}
        """#))
        let id = try await SimklClient(httpClient: mock, clientID: "c").accountID(token: "T0K")
        #expect(id == "12345")
    }

    @Test("account id retains the legacy user-id response fallback")
    func testLegacyAccountID() async throws {
        let mock = MockHTTPClient().on("/users/settings", .json(#"{"user":{"id":"12345"}}"#))
        let id = try await SimklClient(httpClient: mock, clientID: "c").accountID(token: "T0K")
        #expect(id == "12345")
    }

    @Test("addToHistory posts to /sync/history with the bearer token + api key")
    func test_addToHistory() async throws {
        let mock = MockHTTPClient().on("/sync/history", .json("{}"))
        try await SimklClient(httpClient: mock, clientID: "cid")
            .addToHistory(body: Data(#"{"movies":[]}"#.utf8), token: "T0K")
        let req = try #require(mock.lastRequest)
        #expect(req.url?.absoluteString.contains("/sync/history") == true)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer T0K")
        #expect(req.value(forHTTPHeaderField: "simkl-api-key") == "cid")
    }
}

@Suite("SimklTracker (TRACK-01)")
struct SimklTrackerTests {
    private func tracker(_ mock: MockHTTPClient, token: String? = "T0K") -> SimklTracker {
        SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { token })
    }

    @Test("a stop at the watched threshold adds the movie to history")
    func test_stopMarksWatched() async throws {
        let mock = MockHTTPClient().on("/sync/history", .json("{}"))
        // Exactly at the bar: the comparison is >=, so the boundary is the case worth stating.
        await tracker(mock).scrobble(.stop, item: TrackedItem(id: MediaIdentifier(550, .movie)),
                                     progress: SimklTracker.watchedProgress)
        let body = String(decoding: try #require(mock.lastRequest?.httpBody), as: UTF8.self)
        #expect(body.contains("\"movies\""))
        #expect(body.contains("\"tmdb\":550"))
    }

    @Test("an episode watched nests show + season/number")
    func test_episodeMarksWatched() async throws {
        let mock = MockHTTPClient().on("/sync/history", .json("{}"))
        await tracker(mock).scrobble(.stop, item: TrackedItem(id: MediaIdentifier(1399, .tv), season: 3, episode: 9), progress: 100)
        let body = String(decoding: try #require(mock.lastRequest?.httpBody), as: UTF8.self)
        #expect(body.contains("\"shows\""))
        #expect(body.contains("\"seasons\":[{\"number\":3"))   // SIMKL nests season as its own `number`
        #expect(body.contains("\"episodes\":[{\"number\":9}]"))
    }

    @Test("start/pause, below-threshold stops, and a missing token do nothing")
    func test_noopCases() async {
        let mock = MockHTTPClient().on("/sync/history", .json("{}"))
        let item = TrackedItem(id: MediaIdentifier(1, .movie))
        await tracker(mock).scrobble(.start, item: item, progress: 95)
        await tracker(mock).scrobble(.pause, item: item, progress: 95)
        // Just under the bar, relative to it so this case survives the bar moving.
        await tracker(mock).scrobble(.stop, item: item, progress: SimklTracker.watchedProgress - 1)
        await tracker(mock, token: nil).scrobble(.stop, item: item, progress: 99)  // disconnected
        #expect(mock.requestCount == 0)
    }

    /// One stop must not produce two answers. At 80 — the watched bar — a stop between the two marked
    /// a title watched on SIMKL while the local record stayed in progress, so Continue Watching went on
    /// offering it and the row drew a partial bar (#33 item 5). The scrobble reports percent and the library
    /// keeps a fraction; that is the only difference between them, and this is what keeps it so.
    /// This ties the scrobble to the library only. What ties the library to the shared policy is
    /// `SyncCoreTests.watchedThresholdMatchesThePolicy`, which asks the vendored binary — two Swift constants
    /// compared to each other would move together and prove nothing about den-core.
    @Test("the scrobble bar is the library's own, not a second opinion")
    func test_thresholdMatchesTheLibrary() {
        #expect(SimklTracker.watchedProgress == LibraryRecord.watchedThreshold * 100)
    }
}
