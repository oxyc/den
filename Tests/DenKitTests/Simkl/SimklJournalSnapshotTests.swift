import Foundation
import Testing
@testable import DenKit

/// The snapshot delivery judges every queued command against: what SIMKL holds right now, reduced to watched
/// marks, watchlist entries and ratings.
///
/// Its `episodesComplete` is the load-bearing part. It says whether an episode ABSENT from `watched` may be
/// read as unwatched — and while it was false, every episode un-watch in the outbox was held forever with
/// nothing in the log to say why.
@Suite("SimklTracker — the journal snapshot delivery judges against")
struct SimklJournalSnapshotTests {
    /// A token per tracker: the journal cache is keyed by the token's hash and persists, so sharing one would
    /// let a suite read another test's snapshot.
    private func tracker(_ mock: MockHTTPClient) -> SimklTracker {
        let token = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"),
                            token: { token }, circuit: TrackerCircuit(), cacheDirectories: [directory])
    }

    private let activities = #"{"movies":{"completed":"2026-01-01T00:00:00Z"},"tv_shows":{"completed":"2026-01-02T00:00:00Z"}}"#

    private func mock() -> MockHTTPClient {
        let all = #"""
            {"movies":[{"status":"plantowatch","added_to_watchlist_at":"2026-01-01T00:00:00Z",
            "movie":{"ids":{"tmdb":603}}}],"shows":[{"status":"completed",
            "last_watched_at":"2026-01-02T00:00:00Z","user_rating":8,
            "added_to_watchlist_at":"2026-01-01T00:00:00Z","show":{"ids":{"tmdb":1399}},
            "seasons":[{"number":1,"episodes":[{"number":1,"watched":true,
            "watched_at":"2026-01-02T00:00:00Z"},{"number":2,"watched":true},
            {"number":3,"watched":false}]}]}],"anime":[]}
            """#
        return MockHTTPClient()
            .on("/sync/activities", .json(activities))
            .on("/sync/all-items", .json(all))
    }

    @Test("a completed show reports both its title mark and the episodes it names")
    func test_watchedMarks() async throws {
        let mock = mock()
        let snapshot = try await tracker(mock).journalSnapshot()
        #expect(mock.requestCount == 2, "one activities call plus one aggregate all-items call")
        #expect(!mock.requestedURLs.contains { $0.contains("/all-items/shows") || $0.contains("/all-items/movies") })
        let series = MediaIdentifier(1399, .tv)
        #expect(snapshot.watched.contains { $0.item == TrackedItem(id: series) },
                "status completed is a title-level mark")
        #expect(snapshot.watched.contains { $0.item == TrackedItem(id: series, season: 1, episode: 1) })
        // Watched with no time of its own: still watched, stamped at the epoch so any real edit beats it.
        let second = snapshot.watched.first { $0.item == TrackedItem(id: series, season: 1, episode: 2) }
        #expect(second?.watchedAt == Date(timeIntervalSince1970: 0))
        #expect(!snapshot.watched.contains { $0.item == TrackedItem(id: series, season: 1, episode: 3) },
                "an episode SIMKL holds as unwatched is not a mark")
    }

    /// The feed asks for every episode SIMKL knows about, synthesized rows for bulk-completed shows included,
    /// so an episode missing from `watched` really is unwatched. Saying otherwise held un-watches forever.
    @Test("episode coverage is reported complete, so an absent episode means unwatched")
    func test_episodesComplete() async throws {
        #expect(try await tracker(mock()).journalSnapshot().episodesComplete)
    }

    @Test("plantowatch is the watchlist, and a rating comes back with its title")
    func test_watchlistAndRatings() async throws {
        let snapshot = try await tracker(mock()).journalSnapshot()
        #expect(snapshot.watchlist.contains { $0.id == MediaIdentifier(603, .movie) })
        #expect(snapshot.ratings.contains { $0.id == MediaIdentifier(1399, .tv) && $0.rating == 8 })
        // SIMKL carries no per-item rating time, so a pulled rating never outranks a real local one.
        #expect(snapshot.ratings.first { $0.id == MediaIdentifier(1399, .tv) }?.ratedAt
                == Date(timeIntervalSince1970: 0))
    }

    @Test("a disconnected tracker cannot answer, and says so rather than reporting an empty library")
    func test_unauthorizedWithoutAToken() async {
        let subject = SimklTracker(client: SimklClient(httpClient: mock(), clientID: "c"),
                                   token: { nil }, circuit: TrackerCircuit())
        await #expect(throws: SimklError.unauthorized) { try await subject.journalSnapshot() }
    }

    /// An empty snapshot and a failed one look identical from the outbox, and treating a failure as "SIMKL has
    /// nothing" is how a queue acknowledges work that never landed.
    @Test("a refused read throws instead of answering empty")
    func test_failureIsNotAnEmptySnapshot() async {
        let failing = MockHTTPClient().setFallback(.status(500))
        await #expect(throws: (any Error).self) { try await tracker(failing).journalSnapshot() }
    }
}
