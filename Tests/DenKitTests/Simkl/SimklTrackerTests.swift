import Foundation
import Testing
@testable import DenKit

/// The SIMKL side of delivery. Two rules matter: SIMKL tokens never expire (so there is no refresh
/// path), and every pull is GATED on `/sync/activities` —
/// a naive full pull is what gets a client_id suspended.
@Suite("SimklTracker — delivery and the activities gate")
struct SimklTrackerDeliveryTests {
    private let item = TrackedItem(id: MediaIdentifier(550, .movie))
    private var mark: WatchedMark { WatchedMark(item: item, watchedAt: Date(timeIntervalSince1970: 1_700_000_000)) }

    /// Each tracker gets its OWN circuit unless one is passed. `TrackerCircuit.shared` is process-wide, and
    /// suites run in parallel — a test that opened or reset the shared one raced another suite and made
    /// both flaky, which is a worse bug than the one being tested.
    private func tracker(_ mock: MockHTTPClient, token: String? = "tok",
                         circuit: TrackerCircuit = TrackerCircuit()) -> SimklTracker {
        SimklTracker(client: SimklClient(httpClient: mock, clientID: "cid"), token: { token }, circuit: circuit)
    }

    @Test("a successful write is delivered")
    func test_delivered() async {
        let mock = MockHTTPClient().setFallback(.json("{}"))
        #expect(await tracker(mock).pushWatched([mark]))
        #expect(await tracker(mock).pushRatings([RatingChange(id: item.id, rating: 7,
                                                              ratedAt: Date(timeIntervalSince1970: 1))]))
    }

    @Test("disconnected reports delivered and sends nothing")
    func test_disconnected() async {
        let mock = MockHTTPClient()
        #expect(await tracker(mock, token: nil).pushWatched([mark]))
        #expect(await tracker(mock, token: "").pushUnwatched([item]))
        #expect(mock.requestCount == 0)
    }

    @Test("a rejected write is NOT delivered, so the outbox retains it")
    func test_failureRetained() async {
        for status in [401, 429, 500] {
            let mock = MockHTTPClient().setFallback(.status(status))
            #expect(await tracker(mock).pushWatched([mark]) == false, "status \(status)")
        }
    }

    /// A refused token has to be distinguishable from an outage, or the outbox can never drain again.
    ///
    /// SIMKL reported every failure the same way — `deliver` answered `false` for 401, 429 and 500 alike — and
    /// nothing implemented `refusesCredential`, so `PushOutbox.noteRefusals` could never drop SIMKL from the
    /// writes still owed. SIMKL is the only provider whose acceptance retires anything, so a bad token froze the whole queue and every drain retried work that could not succeed.
    @Test("a refused token opens the circuit, so the outbox stops being owed forever")
    func test_refusedCredentialOpensTheCircuit() async {
        let mock = MockHTTPClient().setFallback(.status(401))
        let subject = tracker(mock)
        #expect(await subject.pushWatched([mark]) == false)
        #expect(await subject.refusesCredential(), "401 is the credential being refused, not a bad minute")
        // And it holds off rather than hammering: a write while the circuit is open costs no request at all.
        let before = mock.requestCount
        #expect(await subject.pushRatings([RatingChange(id: item.id, rating: 7, ratedAt: Date())]) == false)
        #expect(mock.requestCount == before, "a refused tracker is not asked again until the circuit closes")
    }

    /// The other half of the rule, and the one that keeps this from being a footgun: a bad minute must keep
    /// retrying. Pausing SIMKL for half an hour over a 500 or a rate limit would lose writes it would have
    /// taken moments later.
    @Test("a 5xx and a rate limit leave the circuit closed")
    func test_outageDoesNotOpenTheCircuit() async {
        for status in [429, 500, 503] {
            let subject = tracker(MockHTTPClient().setFallback(.status(status)))
            #expect(await subject.pushWatched([mark]) == false, "status \(status)")
            #expect(await subject.refusesCredential() == false, "status \(status) is an outage, not a bad token")
        }
    }

    /// A token that starts working again must not stay paused — nothing tells Den when a key is fixed.
    @Test("a success closes the circuit again")
    func test_successClosesTheCircuit() async {
        let circuit = TrackerCircuit()
        #expect(await tracker(MockHTTPClient().setFallback(.status(401)), circuit: circuit)
            .pushWatched([mark]) == false)
        #expect(await circuit.isOpen(.simkl))
        await circuit.reset()   // stands in for the cooldown elapsing
        #expect(await tracker(MockHTTPClient().setFallback(.json("{}")), circuit: circuit).pushWatched([mark]))
        #expect(await circuit.isOpen(.simkl) == false)
    }

    /// Adds and removes hit different endpoints (add-to-list vs history/remove), so an empty half must
    /// not cost a call and a failing half must fail the push.
    @Test("watchlist adds and removes are separate calls")
    func test_pushListSplits() async {
        let both = [ListChange(id: MediaIdentifier(1, .movie), added: true),
                    ListChange(id: MediaIdentifier(2, .movie), added: false)]

        let ok = MockHTTPClient().setFallback(.json("{}"))
        #expect(await tracker(ok).pushList(both))
        #expect(ok.requestCount == 2)

        let addsOnly = MockHTTPClient().setFallback(.json("{}"))
        #expect(await tracker(addsOnly).pushList([both[0]]))
        #expect(addsOnly.requestCount == 1)

        let none = MockHTTPClient()
        #expect(await tracker(none).pushList([]))
        #expect(none.requestCount == 0)
    }

    /// The gate's failure mode is the dangerous one: treating a failed activities call as "nothing
    /// changed" would advance the watermark past a window whose changes were never read.
    @Test("a failed activities call flags the pull rather than reporting an empty category")
    func test_activitiesFailureHoldsTheWatermark() async {
        let mock = MockHTTPClient().setFallback(.status(500))
        let subject = tracker(mock)
        #expect(await subject.pullWatchedMovies(since: nil).isEmpty)
        #expect(await subject.consumePullFailure(), "the watermark must not advance over an unread window")
        #expect(await subject.consumePullFailure() == false, "the flag is one-shot")
    }

    @Test("no token → no pull, and no request")
    func test_pullDisconnected() async {
        let mock = MockHTTPClient()
        let subject = tracker(mock, token: nil)
        #expect(await subject.pullWatchedMovies(since: nil).isEmpty)
        #expect(await subject.pullWatchlist(since: nil).isEmpty)
        #expect(await subject.pullRatings(since: nil).isEmpty)
        #expect(mock.requestCount == 0)
        #expect(await subject.consumePullFailure() == false, "not connected is not a failure")
    }

    @Test("reachable() follows whether SIMKL answers")
    func test_reachable() async {
        #expect(await tracker(MockHTTPClient().setFallback(.json("{}"))).reachable())
        #expect(await tracker(MockHTTPClient().setFallback(.status(401))).reachable() == false)
        #expect(await tracker(MockHTTPClient(), token: nil).reachable() == false)
    }
}
