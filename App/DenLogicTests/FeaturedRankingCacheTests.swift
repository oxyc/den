import DenKit
import Foundation
import Testing
@testable import Den

@Suite("Featured ranking cache")
struct FeaturedRankingCacheTests {
    private enum Failure: Error { case unavailable }
    private func item(_ source: RatingSource) -> MediaItem {
        MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
            posterPath: "/f.jpg", backdropPath: nil, voteAverage: source == .tmdb ? 8.4 : 7.4,
            releaseDate: nil, ratingSource: source, voteCount: 100
        )
    }

    @Test("the durable billboard snapshot strips TMDB scores and counts but keeps Atlas IMDb")
    func sourceBoundary() throws {
        let tmdbData = try JSONEncoder().encode(KeptSlide(item(.tmdb)))
        let tmdbJSON = try #require(JSONSerialization.jsonObject(with: tmdbData) as? [String: Any])
        #expect(tmdbJSON["voteAverage"] as? Double == 0)
        #expect(tmdbJSON["voteCount"] == nil)
        let tmdb = try JSONDecoder().decode(KeptSlide.self, from: tmdbData).item
        #expect(tmdb.voteAverage == 0)
        #expect(tmdb.voteCount == nil)

        let imdb = try JSONDecoder().decode(
            KeptSlide.self, from: JSONEncoder().encode(KeptSlide(item(.imdb)))
        ).item
        #expect(imdb.voteAverage == 7.4)
        #expect(imdb.ratingSource == .imdb)
        #expect(imdb.voteCount == nil, "the count is TMDB metadata even when the displayed score is IMDb")
    }

    @Test("a legacy unbounded TMDB snapshot no longer serves its score")
    func legacySnapshot() throws {
        let data = Data(#"""
        {"identifier":{"id":550,"mediaType":"movie"},"title":"Fight Club","overview":"",
         "posterPath":"/f.jpg","backdropPath":null,"voteAverage":8.4,"ratingSource":"tmdb",
         "releaseDate":null,"genreIDs":[],"originalLanguage":null,"popularity":0}
        """#.utf8)
        let kept = try JSONDecoder().decode(KeptSlide.self, from: data)
        #expect(kept.item.voteAverage == 0)
        #expect(kept.why == nil, "snapshots written before explanations remain readable")
    }

    @Test("the durable billboard snapshot keeps atlas's explanation terms")
    func keepsWhy() throws {
        let why = RecommendWhy(score: 0.8, fit: 0.7, similar: 0.6, profile: 0.5, people: 0.2,
                               confidence: 0.9, fresh: 0.1, arrived: 0.8, quality: 0.7, buzz: 0.4,
                               reason: "arrived")
        let data = try JSONEncoder().encode(KeptSlide(item(.imdb), why: why))
        let kept = try JSONDecoder().decode(KeptSlide.self, from: data)
        #expect(kept.why == why)
        #expect(kept.why?.explanation == "New on streaming")
    }

    private func slide(_ id: Int) -> KeptSlide {
        KeptSlide(MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil))
    }

    @Test("a member's kept personal ranking opens the billboard while it is under a day old")
    @MainActor
    func keptPersonalOpensFirst() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let personal = KeptPersonal(at: now.addingTimeInterval(-3600), slides: [slide(1), slide(2)])
        let opened = FeaturedRanking.opening(member: true, personal: personal, shared: [slide(9)], now: now)
        #expect(opened.personal)
        #expect(opened.items.map(\.tmdbID.rawValue) == [1, 2])

        let stale = KeptPersonal(at: now.addingTimeInterval(-90_000), slides: [slide(1)])
        let fallback = FeaturedRanking.opening(member: true, personal: stale, shared: [slide(9)], now: now)
        #expect(!fallback.personal)
        #expect(fallback.items.map(\.tmdbID.rawValue) == [9], "a day-old ranking gives way to the shared one")

        let guest = FeaturedRanking.opening(member: false, personal: personal, shared: [slide(9)], now: now)
        #expect(guest.items.map(\.tmdbID.rawValue) == [9], "a TV with no library opens on the shared answer")
    }

    @Test("Visitor ignores an Owner-only retained personal snapshot")
    @MainActor
    func visitorDoesNotWarmFromOwnerPersonalCache() {
        #expect(!FeaturedRanking.hasKept(member: false, shared: false, personal: true))
        #expect(FeaturedRanking.hasKept(member: false, shared: true, personal: true))
        #expect(FeaturedRanking.hasKept(member: true, shared: false, personal: true))
    }

    /// Which of atlas's two questions were asked, and in what order the answers were handed on.
    @MainActor
    private final class Asked {
        var shared = 0, personal = 0
        var yielded: [Bool] = []
    }

    @MainActor
    private func ask(member: Bool, openedPersonal: Bool) async -> Asked {
        let asked = Asked()
        let answer = RecommendAnswer(slides: [MediaIdentifier(1, .movie)])
        await FeaturedRanking.ask(member: member, openedPersonal: openedPersonal,
                                  shared: { asked.shared += 1; return answer },
                                  personal: { asked.personal += 1; return answer },
                                  yield: { _, personal in asked.yielded.append(personal) })
        return asked
    }

    @Test("a TV with no library gets the shared GET only")
    @MainActor
    func guestAsksSharedOnly() async {
        let asked = await ask(member: false, openedPersonal: false)
        #expect(asked.shared == 1)
        #expect(asked.personal == 0)
        #expect(asked.yielded == [false])
    }

    @Test("a member gets the shared pool first, then atlas's ranking for its library")
    @MainActor
    func memberAsksBoth() async {
        let asked = await ask(member: true, openedPersonal: false)
        #expect(asked.shared == 1)
        #expect(asked.personal == 1)
        #expect(asked.yielded == [false, true])
    }

    @Test("a member that opened on its kept ranking skips the shared pool and still re-ranks")
    @MainActor
    func keptPersonalSkipsShared() async {
        let asked = await ask(member: true, openedPersonal: true)
        #expect(asked.shared == 0)
        #expect(asked.yielded == [true])
    }

    @Test("ranking preserves a healthy lane and still reports the partial Atlas failure")
    @MainActor
    func partialFailureKeepsAnswerAndThrows() async {
        let answer = RecommendAnswer(slides: [MediaIdentifier(1, .movie)])
        var yielded: [Bool] = []
        await #expect(throws: Failure.unavailable) {
            try await FeaturedRanking.askReporting(
                member: true, openedPersonal: false,
                shared: { answer }, personal: { throw Failure.unavailable },
                yield: { _, personal in yielded.append(personal) }
            )
        }
        #expect(yielded == [false], "the healthy shared slides remain visible beside one Retry")
    }

    @Test("an authoritative empty ranking finishes empty while a total outage remains failed")
    @MainActor
    func emptyAndFailureStayDistinct() async throws {
        var yielded = false
        try await FeaturedRanking.askReporting(
            member: false, openedPersonal: false, shared: { nil }, personal: { nil },
            yield: { _, _ in yielded = true }
        )
        #expect(!yielded)
        await #expect(throws: Failure.unavailable) {
            try await FeaturedRanking.askReporting(
                member: false, openedPersonal: false,
                shared: { throw Failure.unavailable }, personal: { nil }, yield: { _, _ in }
            )
        }
    }

    @Test("ranking cancellation is cancellation, never a stale outage notice")
    @MainActor
    func cancellationStaysSilent() async {
        await #expect(throws: CancellationError.self) {
            try await FeaturedRanking.askReporting(
                member: false, openedPersonal: false,
                shared: { throw CancellationError() }, personal: { nil }, yield: { _, _ in }
            )
        }
    }

    @Test("a personal ranking never replaces the slide on screen")
    @MainActor
    func personalKeepsSlideOnScreen() {
        let item = { (id: Int) in slide(id).item }
        let shown = [item(1), item(2), item(3)]
        let why = { (reason: String) in
            RecommendWhy(score: 1, fit: 1, profile: 0, people: 0, confidence: 1, fresh: 1, arrived: 0, quality: 1,
                         buzz: 0, reason: reason)
        }
        let onScreen = MediaIdentifier(2, .movie)
        let swapped = FeaturedRanking.swappingIn(
            ([item(2), item(8), item(9)], [onScreen: why("profile"), MediaIdentifier(8, .movie): why("people")]),
            after: (shown, [onScreen: why("buzz"), MediaIdentifier(3, .movie): why("quality")]),
            at: 1, maxItems: 40)
        #expect(swapped.items.map(\.tmdbID.rawValue) == [1, 2, 8, 9])
        #expect(swapped.reasons[onScreen]?.reason == "buzz", "the slide on screen keeps what it says")
        #expect(swapped.reasons[MediaIdentifier(8, .movie)]?.reason == "people")
        #expect(swapped.reasons[MediaIdentifier(3, .movie)] == nil, "a replaced slide's reason goes with it")
        let capped = FeaturedRanking.swappingIn(([item(8), item(9)], [:]), after: (shown, [:]), at: 2, maxItems: 3)
        #expect(capped.items.map(\.tmdbID.rawValue) == [1, 2, 3], "the slide on screen outlasts the cap")
    }
}
