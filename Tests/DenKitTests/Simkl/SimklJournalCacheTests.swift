import Foundation
import Testing
@testable import DenKit

/// The journal cache's own paths, which had none of their own tests despite the file's comments describing two
/// bugs already shipped in this logic.
///
/// Each case drives a SECOND tracker over the SAME directory, which is how the cache is reached in the state
/// that matters: a snapshot already persisted, so the next refresh takes the delta path rather than enumerating
/// from nothing. Same token throughout, since the cache file is keyed by the token's fingerprint.
@Suite("SimklJournalCache — delta, removals and where the file lives")
struct SimklJournalCacheTests {
    private let token = "cache-tests-token"

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tracker(_ mock: MockHTTPClient, in directories: [URL]) -> SimklTracker {
        SimklTracker(client: SimklClient(httpClient: mock, clientID: "c"), token: { token },
                     circuit: TrackerCircuit(), cacheDirectories: directories)
    }

    /// `removed_from_list` lives INSIDE a category, and `SimklActivities.removed` is the newest across them —
    /// a top-level key parses as nothing, which is silently indistinguishable from no removals at all.
    private func activities(_ stamp: String, removed: String? = nil) -> String {
        let removal = removed.map { ",\"removed_from_list\":\"\($0)\"" } ?? ""
        return "{\"tv_shows\":{\"completed\":\"\(stamp)\"\(removal)}}"
    }

    private func shows(_ ids: [Int]) -> String {
        let entries = ids.map { #"{"status":"completed","show":{"ids":{"tmdb":\#($0)}}}"# }
        return "{\"shows\":[\(entries.joined(separator: ","))]}"
    }

    private func mock(_ stamp: String, removed: String? = nil, shows ids: [Int]) -> MockHTTPClient {
        MockHTTPClient()
            .on("/sync/activities", .json(activities(stamp, removed: removed)))
            .on("/sync/all-items/shows", .json(shows(ids)))
            .on("/sync/all-items/movies", .json(#"{"movies":[]}"#))
            .on("/sync/all-items/anime", .json(#"{"anime":[]}"#))
            // The delta and the id-only enumeration are both /sync/all-items with no type.
            .on("/sync/all-items", .json(shows(ids)))
    }

    private func series(_ id: Int) -> TrackedItem { TrackedItem(id: MediaIdentifier(id, .tv)) }

    /// A newer activity stamp takes the delta path: what the delta names is merged ONTO what was held, rather
    /// than replacing it. Getting this wrong loses every title the delta did not happen to mention.
    @Test("a delta is merged onto the snapshot already held")
    func test_deltaMergesOntoPrior() async throws {
        let dir = [try directory()]
        let cold = mock("2026-01-01T00:00:00Z", shows: [1399])
        let first = try await tracker(cold, in: dir).journalSnapshot()
        #expect(cold.requestCount == 2, "cold = activities + one aggregate all-items request")
        #expect(!cold.requestedURLs.contains {
            $0.contains("/all-items/shows") || $0.contains("/all-items/movies") || $0.contains("/all-items/anime")
        })
        #expect(first.watched.contains { $0.item == series(1399) })

        let delta = mock("2026-02-01T00:00:00Z", shows: [999])
        let second = try await tracker(delta, in: dir).journalSnapshot()
        #expect(delta.requestCount == 2, "delta = activities + one aggregate date_from request")
        #expect(second.watched.contains { $0.item == series(999) }, "the delta's own title")
        #expect(second.watched.contains { $0.item == series(1399) }, "and the one it never mentioned")
    }

    /// An unchanged watermark is served from the cache without asking for items at all — the whole reason the
    /// cache exists, since a naive full pull risks a client_id suspension.
    @Test("an unchanged watermark costs no item request")
    func test_unchangedWatermarkServesTheCache() async throws {
        let dir = [try directory()]
        _ = try await tracker(mock("2026-01-01T00:00:00Z", shows: [1399]), in: dir).journalSnapshot()

        let again = mock("2026-01-01T00:00:00Z", shows: [1399])
        let snapshot = try await tracker(again, in: dir).journalSnapshot()
        #expect(snapshot.watched.contains { $0.item == series(1399) })
        #expect(again.requestCount == 1, "the activities call alone answered it — no items were fetched")
    }

    /// A removal is the one change a delta cannot express: it says what exists now, never what stopped
    /// existing. So a changed removal stamp re-enumerates the ids and drops whatever is no longer among them —
    /// without which the snapshot keeps a removed title and triage acknowledges a push that never landed.
    @Test("a changed removal stamp drops titles no longer in the account")
    func test_removalReenumerates() async throws {
        let dir = [try directory()]
        _ = try await tracker(mock("2026-01-01T00:00:00Z", shows: [1399]), in: dir).journalSnapshot()

        let after = try await tracker(mock("2026-03-01T00:00:00Z", removed: "2026-03-01T00:00:00Z",
                                           shows: [999]), in: dir).journalSnapshot()
        #expect(after.watched.contains { $0.item == series(999) })
        #expect(!after.watched.contains { $0.item == series(1399) },
                "gone from the enumeration, so gone from the snapshot")
    }

    /// A real Apple TV refuses Application Support, so the cache falls back to Caches. The fallback is the
    /// behaviour worth pinning: the first candidate failing is the entire reason there is a second one.
    @Test("an unusable directory falls through to the next")
    func test_fallsBackToTheNextDirectory() async throws {
        let usable = try directory()
        let unusable = URL(fileURLWithPath: "/dev/null/den-simkl-cache")
        let snapshot = try await tracker(mock("2026-01-01T00:00:00Z", shows: [1399]),
                                        in: [unusable, usable]).journalSnapshot()
        #expect(snapshot.watched.contains { $0.item == series(1399) })
        let written = try FileManager.default.contentsOfDirectory(atPath: usable.path)
        #expect(written.contains { $0.hasPrefix("den-simkl-cache-") }, "and the file landed in the second")
    }

    /// With nowhere to put the file the cache cannot answer, and saying so is the point: an empty snapshot
    /// would read as "SIMKL holds nothing" and let the outbox acknowledge work that never landed.
    @Test("no usable directory throws rather than answering empty")
    func test_noUsableDirectoryThrows() async {
        let subject = tracker(mock("2026-01-01T00:00:00Z", shows: [1399]),
                              in: [URL(fileURLWithPath: "/dev/null/nope")])
        await #expect(throws: (any Error).self) { try await subject.journalSnapshot() }
    }
}
