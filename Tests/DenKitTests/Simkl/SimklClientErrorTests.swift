import Foundation
import Testing
@testable import DenKit

/// SIMKL's PIN flow and its error mapping. The flow is the one a viewer sits in front of — a poll that
/// mis-reads "pending" as "failed" strands them on the code screen — and the status mapping is what the
/// circuit breaker keys on, so calling a rate-limit a refusal would mute a working account.
@Suite("SimklClient — auth flow and error mapping")
struct SimklClientErrorTests {
    private func client(_ mock: MockHTTPClient, clientID: String = "cid") -> SimklClient {
        SimklClient(httpClient: mock, clientID: clientID)
    }

    @Test("no client id configured → notConfigured, and nothing is sent")
    func test_notConfigured() async {
        let mock = MockHTTPClient()
        await #expect(throws: SimklError.notConfigured) { try await client(mock, clientID: "").requestPin() }
        #expect(mock.requestCount == 0)
    }

    @Test("a PIN request is parsed, with defaults for the optional fields")
    func test_requestPin() async throws {
        let mock = MockHTTPClient().on("/oauth/pin", .json(#"""
        {"user_code":"ABC123","verification_url":"https://simkl.com/pin","interval":7,"expires_in":600}
        """#))
        let pin = try await client(mock).requestPin()
        #expect(pin.userCode == "ABC123")
        #expect(pin.interval == 7)
        #expect(pin.expiresIn == 600)

        // Absent interval/expiry fall back rather than failing the whole flow.
        let sparse = MockHTTPClient().on("/oauth/pin", .json(#"""
        {"user_code":"XY","verification_url":"https://simkl.com/pin"}
        """#))
        let defaulted = try await client(sparse).requestPin()
        #expect(defaulted.interval == 5)
        #expect(defaulted.expiresIn == 900)
    }

    /// The poll's three outcomes. Getting `pending` wrong is the one a user feels: it ends the flow while
    /// they are still typing the code in.
    @Test("polling maps authorized / pending / slow-down distinctly")
    func test_pollTokenStates() async {
        let authorized = MockHTTPClient().on("/oauth/pin/", .json(#"{"result":"OK","access_token":"tok"}"#))
        if case .authorized(let token) = await client(authorized).pollToken(userCode: "ABC") {
            #expect(token == "tok")
        } else {
            Issue.record("expected .authorized")
        }

        let pending = MockHTTPClient().on("/oauth/pin/", .json(#"{"result":"KO","message":"Authorization pending"}"#))
        if case .pending = await client(pending).pollToken(userCode: "ABC") {} else {
            Issue.record("expected .pending")
        }

        let slow = MockHTTPClient().on("/oauth/pin/", .json(#"{"result":"KO","message":"Slow down"}"#))
        if case .slowDown = await client(slow).pollToken(userCode: "ABC") {} else {
            Issue.record("expected .slowDown")
        }
    }

    @Test("an empty access_token is not an authorization")
    func test_pollEmptyTokenIsPending() async {
        let mock = MockHTTPClient().on("/oauth/pin/", .json(#"{"result":"OK","access_token":""}"#))
        if case .authorized = await client(mock).pollToken(userCode: "ABC") {
            Issue.record("an empty token must never count as authorized")
        }
    }

    @Test("an unreachable or unparseable poll fails with something a viewer can act on")
    func test_pollFailures() async {
        struct Offline: Error {}
        for stub in [MockHTTPClient.Stub.failure(Offline()), .status(500), .json("not json")] {
            let mock = MockHTTPClient().on("/oauth/pin/", stub)
            guard case .failed(let message) = await client(mock).pollToken(userCode: "ABC") else {
                Issue.record("expected .failed")
                continue
            }
            #expect(!message.isEmpty)
        }
    }

    /// The mapping the circuit breaker depends on: 401 is a refused credential, 429 is a bad minute.
    @Test("status codes map to distinct errors")
    func test_statusMapping() async {
        let token = "tok"
        let marks = [WatchedMark(item: TrackedItem(id: MediaIdentifier(550, .movie)),
                                 watchedAt: Date(timeIntervalSince1970: 1))]

        await #expect(throws: SimklError.unauthorized) {
            try await client(MockHTTPClient().setFallback(.status(401))).addWatched(marks, token: token)
        }
        await #expect(throws: SimklError.rateLimited(retryAfter: nil)) {
            try await client(MockHTTPClient().setFallback(.status(429))).addWatched(marks, token: token)
        }
        await #expect(throws: SimklError.http(503)) {
            try await client(MockHTTPClient().setFallback(.status(503))).addWatched(marks, token: token)
        }
    }

    @Test("a transport failure is a transport error, not a status")
    func test_transportError() async {
        struct Offline: Error {}
        let mock = MockHTTPClient().setFallback(.failure(Offline()))
        await #expect(throws: (any Error).self) {
            try await client(mock).activities(token: "tok")
        }
    }

    @Test("a malformed body is a decoding error, not a silent empty")
    func test_decodingError() async {
        let mock = MockHTTPClient().setFallback(.json("<html>maintenance</html>"))
        await #expect(throws: (any Error).self) {
            _ = try await client(mock).activities(token: "tok")
        }
    }

    /// An empty push must not cost a request — an outbox drain with nothing in it happens constantly.
    @Test("nothing to push sends nothing")
    func test_emptyPushesAreNoOps() async throws {
        let mock = MockHTTPClient().setFallback(.json("{}"))
        try await client(mock).addWatched([], token: "tok")
        try await client(mock).removeWatched([], token: "tok")
        #expect(mock.requestCount == 0)
    }

    @Test("every authorized call carries the api key and the bearer token")
    func test_authHeaders() async throws {
        let mock = MockHTTPClient().setFallback(.json(#"{"all":{}}"#))
        _ = try? await client(mock).activities(token: "tok")
        let request = mock.lastRequest
        #expect(request?.value(forHTTPHeaderField: "simkl-api-key") == "cid")
        #expect(request?.value(forHTTPHeaderField: "Authorization") == "Bearer tok")

        // The PIN endpoints are pre-auth: an Authorization header there is meaningless.
        let pin = MockHTTPClient().on("/oauth/pin", .json(#"{"user_code":"A","verification_url":"u"}"#))
        _ = try? await client(pin).requestPin()
        #expect(pin.lastRequest?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    // MARK: - Activities-gated pulls

    /// The activities call is what keeps Den off SIMKL's naughty list: a naive full pull gets the
    /// client_id suspended, so every category read is gated on a timestamp from here.
    @Test("activities parses each category's timestamp, and tolerates missing ones")
    func test_activities() async throws {
        let mock = MockHTTPClient().setFallback(.json(#"""
        {"movies":{"completed":"2026-08-20T10:00:00Z","plantowatch":"2026-08-19T10:00:00Z",
                   "rated_at":"2026-08-18T10:00:00Z"},
         "tv_shows":{"completed":"2026-08-17T10:00:00Z"}}
        """#))
        let activities = try await client(mock).activities(token: "tok")
        #expect(activities.moviesCompleted != nil)
        #expect(activities.watchlist != nil)
        #expect(activities.moviesRated != nil)
        #expect(activities.showsCompleted != nil)
        // Absent categories are nil, not "the epoch" — a bogus early date would re-pull everything.
        #expect(activities.showsWatchlist == nil)
        #expect(activities.showsRated == nil)
    }

    @Test("an empty activities body yields all-nil rather than failing the sync")
    func test_activitiesEmpty() async throws {
        let activities = try await client(MockHTTPClient().setFallback(.json("{}"))).activities(token: "tok")
        #expect(activities.moviesCompleted == nil)
        #expect(activities.showsCompleted == nil)
    }

    @Test("a delta pull sends date_from; a full pull omits it")
    func test_allItemsDateFrom() async throws {
        let delta = MockHTTPClient().setFallback(.json(#"{"movies":[]}"#))
        _ = try await client(delta).allMovies(dateFrom: Date(timeIntervalSince1970: 1_700_000_000), token: "tok")
        #expect(delta.requestedURLs.last?.contains("date_from") == true)

        let full = MockHTTPClient().setFallback(.json(#"{"movies":[]}"#))
        _ = try await client(full).allMovies(dateFrom: nil, token: "tok")
        #expect(full.requestedURLs.last?.contains("date_from") == false,
                "a full pull is the connect-time case and carries no cursor")
    }

    @Test("shows and movies read their own halves of the response")
    func test_allItemsDecodeTheirOwnKey() async throws {
        // A movies response carries no `shows` key — asking for shows must yield nothing, not throw.
        let moviesOnly = MockHTTPClient().setFallback(.json(#"{"movies":[]}"#))
        #expect(try await client(moviesOnly).allShows(dateFrom: nil, token: "tok").isEmpty)

        let showsOnly = MockHTTPClient().setFallback(.json(#"{"shows":[]}"#))
        #expect(try await client(showsOnly).allMovies(dateFrom: nil, token: "tok").isEmpty)
    }

    // MARK: - Lists and ratings

    @Test("an empty list change sends nothing")
    func test_emptyListOps() async throws {
        let mock = MockHTTPClient().setFallback(.json("{}"))
        try await client(mock).addToList([], status: "plantowatch", token: "tok")
        try await client(mock).removeFromList([], token: "tok")
        try await client(mock).syncRatings([], token: "tok")
        #expect(mock.requestCount == 0)
    }

    /// Set and clear are two different SIMKL endpoints, so a batch containing both must produce both
    /// calls — sending only one silently drops half the user's changes.
    @Test("ratings split into set and remove calls")
    func test_ratingsSplit() async throws {
        let id = MediaIdentifier(550, .movie)
        let at = Date(timeIntervalSince1970: 1)

        let setOnly = MockHTTPClient().setFallback(.json("{}"))
        try await client(setOnly).syncRatings([RatingChange(id: id, rating: 8, ratedAt: at)], token: "tok")
        #expect(setOnly.requestCount == 1)
        #expect(setOnly.requestedURLs.last?.contains("/sync/ratings") == true)

        let clearOnly = MockHTTPClient().setFallback(.json("{}"))
        try await client(clearOnly).syncRatings([RatingChange(id: id, rating: nil, ratedAt: at)], token: "tok")
        #expect(clearOnly.requestCount == 1)
        #expect(clearOnly.requestedURLs.last?.contains("remove") == true)

        let both = MockHTTPClient().setFallback(.json("{}"))
        try await client(both).syncRatings([RatingChange(id: id, rating: 8, ratedAt: at),
                                            RatingChange(id: MediaIdentifier(551, .movie), rating: nil, ratedAt: at)],
                                           token: "tok")
        #expect(both.requestCount == 2, "a set and a clear are different endpoints")
    }

    @Test("a rejected list write surfaces its status so the outbox retains the change")
    func test_listWriteErrors() async {
        let ids = [MediaIdentifier(550, .movie)]
        await #expect(throws: SimklError.unauthorized) {
            try await client(MockHTTPClient().setFallback(.status(401)))
                .addToList(ids, status: "plantowatch", token: "tok")
        }
        await #expect(throws: SimklError.rateLimited(retryAfter: nil)) {
            try await client(MockHTTPClient().setFallback(.status(429))).removeFromList(ids, token: "tok")
        }
    }
}
