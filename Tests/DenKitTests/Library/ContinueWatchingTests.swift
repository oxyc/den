import Foundation
import Testing
@testable import DenKit

/// The Swift face of `continue_entry`: that each shape of watch state reaches the policy intact and that every
/// answer comes back with the code a client is allowed to branch on.
///
/// These assert the CODE, never the prose. `reason` exists for whoever reads the log and is free to be reworded;
/// a test that pinned it would fail on an edit that changed nothing, and a client that branched on it would
/// read "dismissed" as "I have not fetched the layout yet" — which is the bug the code field was added to stop.
@Suite("Continue Watching decided by the shared policy")
struct ContinueWatchingTests {
    private func season(_ n: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(9000 + n), seasonNumber: n, name: "Season \(n)", overview: "",
               posterPath: nil, episodeCount: episodes, airDate: nil)
    }

    private func at(_ season: Int, _ episode: Int) -> EpisodeCoord {
        EpisodeCoord(season: season, episode: episode)
    }

    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    /// The stable half of the answer: "resume"/"next" for the two that show a series, else the none-code.
    private func code(_ decision: ContinueDecision) -> String {
        switch decision {
        case .resume: return "resume"
        case .next: return "next"
        case .upcoming: return "upcoming"
        case .none(let code, _): return code
        }
    }

    private func episode(_ decision: ContinueDecision) -> EpisodeCoord? {
        switch decision {
        case .resume(let at, _, _), .next(let at, _), .upcoming(let at, _, _): return at
        case .none: return nil
        }
    }

    // MARK: Dexter: Resurrection, 2026-10-31 — S2E1 finished yesterday, the only aired episode of S2

    /// Noon on Saturday 31 October 2026 in Helsinki.
    private let saturday = Date(timeIntervalSince1970: 1_793_440_800)
    private let helsinki = TimeZone(identifier: "Europe/Helsinki")!

    private func dexterAiring(next date: String, status: SeriesAiring.Status = .running) throws -> SeriesAiring {
        let json = """
        {"source": "tvmaze", "status": "\(status.rawValue)", "service": "Paramount+",
         "previous": {"season": 2, "episode": 1, "date": "2026-10-30"},
         "next": {"season": 2, "episode": 2, "date": "\(date)"}, "upcoming": []}
        """
        return try JSONDecoder().decode(SeriesAiring.self, from: Data(json.utf8))
    }

    private func dexter(_ airing: SeriesAiring?, mark: ContinueWatching.Input.Mark? = nil) -> ContinueWatching.Input {
        let finishedAt = saturday.addingTimeInterval(-86_400)
        return .init(mark: mark ?? .init(coord: at(2, 1), fraction: 1, at: finishedAt),
                     finished: at(2, 1), finishedAt: finishedAt,
                     seasons: [season(1, 10), season(2, 10)], lastAired: at(2, 1),
                     schedule: ContinueWatching.Schedule.of(airing, now: saturday, timeZone: helsinki))
    }

    @Test("the airing answer reaches the policy as dated episodes and the viewer's day")
    func test_scheduleFromAiring() throws {
        let schedule = try #require(ContinueWatching.Schedule.of(try dexterAiring(next: "2026-11-06"),
                                                                  now: saturday, timeZone: helsinki))
        #expect(schedule.today == "2026-10-31")
        #expect(!schedule.ended)
        #expect(schedule.episodes.map(\.coord) == [at(2, 1), at(2, 2)])
        #expect(ContinueWatching.Schedule.of(nil, now: saturday) == nil)
    }

    @Test("caught up with the next episode out in 6 days: kept, waiting for S2E2 on Fri 6 Nov")
    func test_caughtUpWaitsForTheNextEpisode() throws {
        let decision = ContinueWatching.decide(dexter(try dexterAiring(next: "2026-11-06")))
        #expect(code(decision) == "upcoming")
        #expect(episode(decision) == at(2, 2))
        if case .upcoming(_, let date, _) = decision { #expect(TMDBDate.day(date) == "2026-11-06") }
    }

    @Test("caught up with the next episode 20 days out drops, as before")
    func test_caughtUpTooFarOutDrops() throws {
        #expect(code(ContinueWatching.decide(dexter(try dexterAiring(next: "2026-11-20")))) == "not_aired")
        #expect(code(ContinueWatching.decide(dexter(nil))) == "not_aired", "no airing answer, no change")
    }

    @Test("an ended series is not kept waiting")
    func test_endedDrops() throws {
        let decision = ContinueWatching.decide(dexter(try dexterAiring(next: "2026-11-06", status: .ended)))
        #expect(code(decision) == "not_aired")
    }

    @Test("a rewatch in progress still resumes whatever is dated next")
    func test_rewatchBeatsTheSchedule() throws {
        let decision = ContinueWatching.decide(dexter(try dexterAiring(next: "2026-11-06"),
                                                      mark: .init(coord: at(1, 3), fraction: 0.4, at: saturday)))
        #expect(code(decision) == "resume")
        #expect(episode(decision) == at(1, 3))
    }

    @Test("a part-watched episode past the front is where the row resumes")
    func test_resume() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(1, 5), fraction: 0.4, at: now),
                                                     finished: at(1, 4), seasons: [season(1, 8)]))
        #expect(code(decision) == "resume")
        #expect(episode(decision) == at(1, 5))
        if case .resume(_, let fraction, _) = decision { #expect(fraction == 0.4) }
        #expect(!decision.reason.isEmpty, "every answer says why, including the ones that show the series")
    }

    @Test("with the front finished and no mark, the next episode is offered")
    func test_nextAfterFinished() {
        let decision = ContinueWatching.decide(.init(finished: at(1, 4), seasons: [season(1, 8)]))
        #expect(code(decision) == "next")
        #expect(episode(decision) == at(1, 5))
        #expect(!decision.reason.isEmpty)
    }

    /// A tracker pull writes bare flags and no mark at all, so a series watched through SIMKL or on another
    /// device has to reach the row on the flag alone.
    @Test("a bare watched flag carries the series as far as a finished mark would")
    func test_nextFromFlagAlone() {
        let decision = ContinueWatching.decide(.init(flag: at(1, 4), seasons: [season(1, 8)]))
        #expect(code(decision) == "next")
        #expect(episode(decision) == at(1, 5))
    }

    /// The 0.02 floor suppresses a *resume*, not the series: opening the next episode for two seconds must not
    /// empty the row for a series the flags carry to S1E4.
    @Test("a barely-started episode is offered as next-up, not as a two-second resume")
    func test_barelyStartedMarkIsNotAResume() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(1, 5), fraction: 0.01, at: now),
                                                     finished: at(1, 4), seasons: [season(1, 8)]))
        #expect(code(decision) == "next")
        #expect(episode(decision) == at(1, 5))
    }

    @Test("a finished finale leaves the row: nothing is listed after it")
    func test_finished() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(1, 8), fraction: 0.99, at: now),
                                                     finished: at(1, 8), seasons: [season(1, 8)]))
        #expect(code(decision) == "finished")
        #expect(episode(decision) == nil)
    }

    @Test("caught up: the next episode is listed but has not aired")
    func test_notAired() {
        let decision = ContinueWatching.decide(.init(finished: at(1, 4), seasons: [season(1, 8)],
                                                     lastAired: at(1, 4)))
        #expect(code(decision) == "not_aired")
    }

    /// Distinct from being finished, and the distinction is the whole reason the codes exist: this device has
    /// simply not fetched the layout, so the series must not be judged as though it had.
    @Test("no season layout yet is its own answer, not a finished series")
    func test_noLayout() {
        let decision = ContinueWatching.decide(.init(finished: at(1, 4)))
        #expect(code(decision) == "no_layout")
    }

    @Test("nothing finished and no mark past the floor keeps the series off the row")
    func test_nothingFinished() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(1, 1), fraction: 0.01, at: now),
                                                     seasons: [season(1, 8)]))
        #expect(code(decision) == "nothing_finished")
    }

    @Test("a dismissal newer than the last activity takes the series off the row")
    func test_dismissed() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(1, 5), fraction: 0.4, at: now),
                                                     finished: at(1, 4), seasons: [season(1, 8)],
                                                     dismissedAt: now.addingTimeInterval(60)))
        #expect(code(decision) == "dismissed")
    }

    @Test("watching it again outranks an older dismissal")
    func test_dismissalOutrankedByNewerActivity() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(1, 5), fraction: 0.4, at: now),
                                                     finished: at(1, 4), seasons: [season(1, 8)],
                                                     dismissedAt: now.addingTimeInterval(-60)))
        #expect(code(decision) == "resume")
    }

    /// A tracker reporting a series complete cannot expire, so it hid shows that were still airing. Where the
    /// layout is known the episodes decide; with no layout there is nothing better to go on.
    @Test("a title the library calls watched still shows when an episode is waiting")
    func test_titleWatchedYieldsToTheEpisodes() {
        let shown = ContinueWatching.decide(.init(finished: at(1, 4), seasons: [season(1, 8)],
                                                  titleWatched: true))
        #expect(code(shown) == "next")
        #expect(episode(shown) == at(1, 5))

        let blind = ContinueWatching.decide(.init(finished: at(1, 4), titleWatched: true))
        #expect(code(blind) == "title_watched", "with no layout, the title-level flag is all there is")
    }

    /// Season 0 is extras, not the show. Offering a Special as what comes after the finale is the disagreement
    /// this policy exists to settle.
    @Test("Specials are not what comes after the finale")
    func test_specialsAreNotNextUp() {
        let decision = ContinueWatching.decide(.init(finished: at(1, 2),
                                                     seasons: [season(0, 3), season(1, 2)]))
        #expect(code(decision) == "finished")
    }

    @Test("with no time for the last finish, a mark resumes only past it")
    func test_untimedFinishIsWeighedByPosition() {
        // E7 finished at an unknown time, then E2 left part-watched: not past E7, so E8 is offered instead.
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(1, 2), fraction: 0.5, at: now),
                                                     finished: at(1, 7), seasons: [season(1, 8)]))
        #expect(code(decision) == "next")
        #expect(episode(decision) == at(1, 8))
    }

    /// An autoplay ran on through S2E2 unwatched; the viewer went back to S2E1.
    @Test("a rewatch in progress resumes though a later episode was finished before it")
    func test_rewatchInProgressResumes() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(2, 1), fraction: 0.3, at: now),
                                                     finished: at(2, 2), finishedAt: now.addingTimeInterval(-3600),
                                                     seasons: [season(1, 10), season(2, 6)]))
        #expect(code(decision) == "resume")
        #expect(episode(decision) == at(2, 1))
    }

    /// `stillAnswers` keeps an answer across new release dates only where den-core does not read them. Held to the
    /// real policy: every answer it keeps is the one den-core gives with the dates, and the two it may not keep are
    /// ones the dates do move.
    @Test("an answer kept across new release dates is the answer den-core gives with them")
    func test_stillAnswersAcrossDates() throws {
        let day = ContinueWatching.Schedule.day(now, timeZone: TimeZone(identifier: "UTC")!)
        let today = try #require(TMDBDate.parse(day))
        let schedule = ContinueWatching.Schedule(episodes: [.init(coord: at(1, 3), date: today),
                                                            .init(coord: at(2, 1), date: today)],
                                                 today: day, ended: false)
        let earlier = now.addingTimeInterval(-3600)
        let cases: [(String, ContinueWatching.Input)] = [
            ("resume", .init(mark: .init(coord: at(1, 2), fraction: 0.5, at: now), finished: at(1, 1),
                             finishedAt: earlier, seasons: [season(1, 4)], lastAired: at(1, 4))),
            ("next", .init(finished: at(1, 2), finishedAt: now, seasons: [season(1, 4)], lastAired: at(1, 4))),
            ("dismissed", .init(mark: .init(coord: at(1, 2), fraction: 1, at: earlier), finished: at(1, 2),
                                finishedAt: earlier, seasons: [season(1, 2)], dismissedAt: now)),
            ("nothing_finished", .init(seasons: [season(1, 2)])),
            ("no_layout", .init(finished: at(1, 2), finishedAt: now)),
            ("title_watched", .init(finished: at(1, 2), finishedAt: now, titleWatched: true)),
            ("finished", .init(finished: at(1, 2), finishedAt: now, seasons: [season(1, 2)], lastAired: at(1, 2))),
            ("not_aired", .init(finished: at(1, 2), finishedAt: now, seasons: [season(1, 4)], lastAired: at(1, 2))),
        ]
        for (expected, input) in cases {
            let undated = ContinueWatching.decide(input)
            #expect(code(undated) == expected)
            var dated = input
            dated.schedule = schedule
            let answer = ContinueWatching.decide(dated)
            if ContinueWatching.stillAnswers(undated, asked: input, for: dated) {
                #expect(answer == undated, "\(expected): kept, so den-core must agree")
            } else {
                #expect(["finished", "not_aired"].contains(expected), "\(expected) is asked again needlessly")
                #expect(answer != undated, "\(expected): the dates move it, which is why it is asked again")
            }
            // Anything else that changes is asked again, whatever the answer.
            var moved = input
            moved.dismissedAt = now.addingTimeInterval(60)
            #expect(!ContinueWatching.stillAnswers(undated, asked: input, for: moved))
        }
    }

    @Test("a finished rewatch continues after itself, not after the furthest finished")
    func test_finishedRewatchContinuesAfterItself() {
        let decision = ContinueWatching.decide(.init(mark: .init(coord: at(2, 1), fraction: 1, at: now),
                                                     finished: at(2, 1), finishedAt: now,
                                                     seasons: [season(1, 10), season(2, 6)]))
        #expect(code(decision) == "next")
        #expect(episode(decision) == at(2, 2))
    }

    @Test("the row places series, holds one with no layout, drops a dismissed film, newest first, series first on a tie")
    func test_rowPlacesHoldsAndOrders() {
        let resuming = MediaIdentifier(1, .tv)
        let held = MediaIdentifier(2, .tv)
        let caughtUp = MediaIdentifier(3, .tv)
        let film = MediaIdentifier(10, .movie)
        let dismissed = MediaIdentifier(11, .movie)
        let tied = MediaIdentifier(12, .movie)
        func decided(_ id: MediaIdentifier, _ input: ContinueWatching.Input,
                     progressAt: Date? = nil) -> ContinueWatching.RowSeries {
            .init(id: id, input: input, decision: ContinueWatching.decide(input), progressAt: progressAt, addedAt: nil)
        }
        let series = [
            decided(resuming, .init(mark: .init(coord: at(1, 2), fraction: 0.4, at: now),
                                    seasons: [season(1, 3)], lastAired: at(1, 3))),
            decided(held, .init(mark: .init(coord: at(1, 1), fraction: 1, at: now.addingTimeInterval(-60)),
                                finished: at(1, 1), finishedAt: now.addingTimeInterval(-60)),
                    // Its library record was touched later than its mark.
                    progressAt: now.addingTimeInterval(120)),
            decided(caughtUp, .init(mark: .init(coord: at(1, 3), fraction: 1, at: now),
                                    finished: at(1, 3), finishedAt: now,
                                    seasons: [season(1, 3)], lastAired: at(1, 3))),
        ]
        let films = [
            ContinueWatching.RowFilm(id: film, progressAt: now.addingTimeInterval(60), dismissedAt: nil),
            ContinueWatching.RowFilm(id: tied, progressAt: now, dismissedAt: nil),
            ContinueWatching.RowFilm(id: dismissed, progressAt: now, dismissedAt: now),
        ]
        let row = ContinueWatching.row(series: series, films: films)
        #expect(row.map(\.id) == [held, film, resuming, tied])
        #expect(row[0].place == .hold(at(1, 1), fraction: 0, finished: true))
        #expect(row[1].place == nil)
        #expect(row[2].place == .resume(at(1, 2), fraction: 0.4))
        #expect(row[0].activity == now.addingTimeInterval(120))
    }
}
