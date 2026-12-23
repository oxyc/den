import Foundation
import Testing
@testable import DenKit

@Suite("SeriesProgress (V2-34/40)", .serialized)
struct SeriesProgressTests {
    private final class RefusalProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String: Int] = [:]
        private let failOp: String?

        init(failOnce op: String? = nil) { failOp = op }

        func intercept(_ request: [String: JSONValue]) throws {
            guard case .string(let op)? = request["op"] else { return }
            lock.lock()
            calls[op, default: 0] += 1
            let count = calls[op] ?? 0
            lock.unlock()
            if op == failOp && count == 1 { throw SyncCore.Failure.rejected("injected") }
        }

        func count(_ op: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return calls[op, default: 0]
        }
    }

    @Test("a refused aired answer retries identical input; successful emptiness memoizes")
    func refusedAiredRetries() {
        SeriesProgress.resetPolicyCacheForTesting()
        let probe = RefusalProbe(failOnce: "aired_episodes")
        let seasons = [season(1, 2)]
        SyncCoreTesting.$refusal.withValue(probe.intercept) {
            #expect(SeriesProgress.airedEpisodes(seasons: seasons, lastAired: nil).isEmpty)
            #expect(SeriesProgress.airedEpisodes(seasons: seasons, lastAired: nil).count == 2)
            #expect(SeriesProgress.airedEpisodes(seasons: seasons, lastAired: nil).count == 2)
        }
        #expect(probe.count("aired_episodes") == 2)

        SeriesProgress.resetPolicyCacheForTesting()
        let emptyProbe = RefusalProbe()
        SyncCoreTesting.$refusal.withValue(emptyProbe.intercept) {
            for _ in 0..<2 {
                #expect(SeriesProgress.airedEpisodes(seasons: [season(1, 0)], lastAired: nil).isEmpty)
            }
        }
        #expect(emptyProbe.count("aired_episodes") == 1)
    }

    @Test("a refused episode-after answer retries identical input")
    func refusedEpisodeAfterRetries() {
        SeriesProgress.resetPolicyCacheForTesting()
        let probe = RefusalProbe(failOnce: "episode_after")
        let seasons = [season(1, 2)]
        let at = EpisodeCoord(season: 1, episode: 1)
        SyncCoreTesting.$refusal.withValue(probe.intercept) {
            #expect(SeriesProgress.episode(after: at, in: seasons).episode == nil)
            #expect(SeriesProgress.episode(after: at, in: seasons).episode == EpisodeCoord(season: 1, episode: 2))
            #expect(SeriesProgress.episode(after: at, in: seasons).episode == EpisodeCoord(season: 1, episode: 2))
        }
        #expect(probe.count("episode_after") == 2)
    }

    @Test("state does not cache an invented empty state after its aired prerequisite refuses")
    func refusedStatePrerequisiteRetries() {
        SeriesProgress.resetPolicyCacheForTesting()
        let probe = RefusalProbe(failOnce: "aired_episodes")
        let seasons = [season(1, 3)]
        SyncCoreTesting.$refusal.withValue(probe.intercept) {
            #expect(SeriesProgress.state(seasons: seasons) { _, _ in false }.totalCount == 0)
            #expect(SeriesProgress.state(seasons: seasons) { _, _ in false }.totalCount == 3)
            #expect(SeriesProgress.state(seasons: seasons) { _, _ in false }.totalCount == 3)
        }
        #expect(probe.count("aired_episodes") == 2)
        #expect(probe.count("series_state") == 1)
    }

    @Test("concurrent identical reads are safe and each memo stays bounded")
    func concurrentReadsAndBound() async {
        SeriesProgress.resetPolicyCacheForTesting()
        let seasons = [season(1, 3)]
        let at = EpisodeCoord(season: 1, episode: 1)
        let answers = await withTaskGroup(of: NextEpisode.self, returning: [NextEpisode].self) { group in
            for _ in 0..<100 {
                group.addTask { SeriesProgress.episode(after: at, in: seasons) }
            }
            var answers: [NextEpisode] = []
            for await answer in group { answers.append(answer) }
            return answers
        }
        #expect(answers.count == 100)
        #expect(answers.allSatisfy { $0 == NextEpisode(episode: EpisodeCoord(season: 1, episode: 2), aired: true) })

        for count in 1...600 {
            _ = SeriesProgress.episode(after: at, in: [season(1, count)])
            _ = SeriesProgress.airedEpisodes(seasons: [season(1, count)], lastAired: nil)
            _ = SeriesProgress.state(seasons: [season(1, count)]) { _, _ in false }
        }
        let sizes = SeriesProgress.policyCacheSizesForTesting()
        #expect(sizes.aired <= 512 && sizes.states <= 512 && sizes.after <= 512)
    }

    @Test("unchanged display re-evaluation does not cross the policy boundary again")
    func unchangedDisplayIsChangeDriven() {
        SeriesProgress.resetPolicyCacheForTesting()
        let seasons = [season(1, 8), season(2, 6)]
        let at = EpisodeCoord(season: 1, episode: 3)

        for _ in 0..<20 {
            _ = SeriesProgress.state(seasons: seasons) { $0 == 1 && $1 <= 2 }
            _ = SeriesProgress.episode(after: at, in: seasons)
            _ = SeriesProgress.episode(after: at, in: seasons)
        }

        let unchanged = SeriesProgress.policyCacheMissesForTesting()
        #expect(unchanged["aired_episodes"] == 1)
        #expect(unchanged["series_state"] == 1)
        #expect(unchanged["episode_after"] == 1)

        _ = SeriesProgress.episode(after: EpisodeCoord(season: 1, episode: 4), in: seasons)
        #expect(SeriesProgress.policyCacheMissesForTesting()["episode_after"] == 2,
                "the relevant episode changing recomputes exactly its answer")
    }
    private func season(_ n: Int, _ episodes: Int) -> Season {
        Season(id: TMDBID(9000 + n), seasonNumber: n, name: "Season \(n)", overview: "",
               posterPath: nil, episodeCount: episodes, airDate: nil)
    }

    @Test("series timeline includes a partial episode without changing scale")
    func test_timelineFraction() {
        let state = SeriesWatchState(watchedCount: 2, totalCount: 10,
                                     nextUp: EpisodeCoord(season: 1, episode: 3))
        #expect(SeriesProgress.timelineFraction(state: state) == 0.2)
        #expect(SeriesProgress.timelineFraction(state: state, currentEpisodeFraction: 0.5) == 0.25)
        #expect(SeriesProgress.timelineFraction(state: state, currentEpisodeFraction: 2) == 0.3)
        #expect(SeriesProgress.timelineFraction(
            state: SeriesWatchState(watchedCount: 0, totalCount: 0, nextUp: nil),
            currentEpisodeFraction: 0.5) == 0)
    }

    @Test("complete when every episode is watched")
    func test_seriesWatchState_complete() {
        let seasons = [season(1, 2), season(2, 2)]
        let state = SeriesProgress.state(seasons: seasons) { _, _ in true }
        #expect(state.isComplete)
        #expect(state.watchedCount == 4 && state.totalCount == 4)
        #expect(state.nextUp == nil)
    }

    @Test("partial → not complete; nextUp is the first unwatched, Specials last")
    func test_seriesWatchState_nextUp() {
        let seasons = [season(0, 1), season(1, 3)]   // Specials + S1
        // S1E1 watched, rest not.
        let state = SeriesProgress.state(seasons: seasons) { s, e in s == 1 && e == 1 }
        #expect(!state.isComplete)
        #expect(state.nextUp == EpisodeCoord(season: 1, episode: 2))   // not the Special
    }

    @Test("Specials don't count towards finishing a series")
    func test_seriesWatchState_specialsExcluded() {
        let seasons = [season(0, 3), season(1, 2)]
        let state = SeriesProgress.state(seasons: seasons) { s, _ in s == 1 }
        #expect(state.isComplete)
        #expect(state.totalCount == 2)
        #expect(state.nextUp == nil)
    }

    @Test("announced-but-unaired episodes don't count; watching to the newest aired one completes it")
    func test_seriesWatchState_unairedExcluded() {
        let seasons = [season(1, 8), season(2, 10)]
        let lastAired = EpisodeCoord(season: 2, episode: 4)
        let watched = { (s: Int, e: Int) in s == 1 || e <= 4 }
        let state = SeriesProgress.state(seasons: seasons, lastAired: lastAired, isWatched: watched)
        #expect(state.isComplete)
        #expect(state.totalCount == 12)
        #expect(SeriesProgress.airedEpisodes(seasons: seasons, lastAired: lastAired).last == lastAired)
    }

    @Test("a Special as the newest aired episode says nothing about the regular seasons")
    func test_nextEpisode_airedAgainstSpecial() {
        let seasons = [season(2, 9), season(3, 10)]
        let at = EpisodeCoord(season: 3, episode: 8)
        // A Special, and an unknown newest-aired, both leave the regular seasons unjudged: S3E9 counts as out.
        #expect(SeriesProgress.episode(after: at, in: seasons, lastAired: EpisodeCoord(season: 0, episode: 7)).aired)
        #expect(SeriesProgress.episode(after: at, in: seasons, lastAired: nil).aired)
        // Listed but not out yet is not the same as nothing listed: the episode comes back, the flag does not.
        let waiting = SeriesProgress.episode(after: at, in: seasons, lastAired: EpisodeCoord(season: 2, episode: 9))
        #expect(waiting.episode == EpisodeCoord(season: 3, episode: 9))
        #expect(!waiting.aired)
    }

    /// What a season-level mark may touch: the open season's aired episodes and nothing else. A Specials tab
    /// yields none, so the control cannot write rows that every count in the app excludes.
    @Test("one season's aired episodes: that season only, no Specials, nothing unaired")
    func test_airedEpisodes_inOneSeason() {
        let seasons = [season(0, 3), season(1, 8), season(2, 10)]
        let lastAired = EpisodeCoord(season: 2, episode: 4)
        let first = SeriesProgress.airedEpisodes(seasons: seasons, lastAired: lastAired, inSeason: 1)
        #expect(first == (1...8).map { EpisodeCoord(season: 1, episode: $0) })
        // S2 lists ten, four have aired.
        #expect(SeriesProgress.airedEpisodes(seasons: seasons, lastAired: lastAired, inSeason: 2)
            == (1...4).map { EpisodeCoord(season: 2, episode: $0) })
        #expect(SeriesProgress.airedEpisodes(seasons: seasons, lastAired: lastAired, inSeason: 0).isEmpty)
        // A season TMDB lists but that has no episodes yet is empty, not a crash on `1...0`.
        #expect(SeriesProgress.airedEpisodes(seasons: [season(3, 0)], lastAired: nil, inSeason: 3).isEmpty)
    }

    @Test("continue label reads Continue / Play Next / Play per kind (AUD-03 AC3)")
    func test_continueTarget_smartLabel() {
        let resume = ContinueTarget(episode: EpisodeCoord(season: 2, episode: 3), resumeFraction: 0.4, kind: .resume)
        let next = ContinueTarget(episode: EpisodeCoord(season: 2, episode: 4), resumeFraction: 0, kind: .next)
        let start = ContinueTarget(episode: EpisodeCoord(season: 1, episode: 1), resumeFraction: 0, kind: .start)
        #expect(resume.label == "Continue Watching")
        #expect(next.label == "Play Next · S2 · E4")
        #expect(start.label == "Play · S1 · E1")
    }

    /// `state().nextUp` and Continue Watching answer DIFFERENT questions, and a UI that mixes them shows
    /// one episode and acts on another — the detail page offered "Play S2E4" beside a Sources button
    /// listing S1E3's streams. `nextUp` is "the earliest episode you haven't watched"; Continue is
    /// "on from where you were". They coincide only while a history has no holes, which is exactly why the
    /// mismatch survived: watching out of order, or bailing on one episode, is enough to separate them.
    ///
    /// Anything the viewer will PLAY must use the Continue Watching entry. `nextUp` is for completion state.
    @Test("nextUp and Continue Watching diverge on a history with a gap")
    func test_nextUpDivergesFromContinueWatching() {
        let seasons = [season(1, 4), season(2, 4)]
        // S1E1, S1E2 and S2E3 watched — S1E3 was skipped, and S2E3 is the most recent.
        let watched: Set<EpisodeCoord> = [EpisodeCoord(season: 1, episode: 1),
                                          EpisodeCoord(season: 1, episode: 2),
                                          EpisodeCoord(season: 2, episode: 3)]
        let state = SeriesProgress.state(seasons: seasons) { s, e in
            watched.contains(EpisodeCoord(season: s, episode: e))
        }
        #expect(state.nextUp == EpisodeCoord(season: 1, episode: 3))   // the earliest hole

        let finished = EpisodeCoord(season: 2, episode: 3)
        let decision = ContinueWatching.decide(.init(
            mark: .init(coord: finished, fraction: 0.99, at: Date(timeIntervalSince1970: 100)),
            finished: finished, finishedAt: Date(timeIntervalSince1970: 100), seasons: seasons))
        guard case .next(let next, _) = decision else {
            Issue.record("expected the next episode, got \(decision)")
            return
        }
        #expect(next == EpisodeCoord(season: 2, episode: 4))  // on from where you were

        #expect(state.nextUp != next, "the two must be free to differ — mixing them is the bug")
    }

    @Test("episode(after:) advances within a season, then to the next season's E1")
    func test_episodeAfter() {
        let seasons = [season(1, 2), season(2, 2)]
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 1, episode: 1), in: seasons).episode
            == EpisodeCoord(season: 1, episode: 2))
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 1, episode: 2), in: seasons).episode
            == EpisodeCoord(season: 2, episode: 1))
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 2, episode: 2), in: seasons).episode == nil)
    }

    /// What both Apple players auto-advance into. The TV walked TMDB itself and the iPhone took the next entry of
    /// its own list; the web still orders Specials last, so its finale can roll into S0E1.
    @Test("a finale rolls into the next regular season, never into the Specials, and steps over a gap")
    func test_episodeAfter_rollover() {
        let seasons = [season(0, 3), season(1, 2), season(2, 2), season(4, 1)]
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 1, episode: 2), in: seasons).episode
            == EpisodeCoord(season: 2, episode: 1))
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 2, episode: 2), in: seasons).episode
            == EpisodeCoord(season: 4, episode: 1), "a gap in the numbering is stepped over")
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 4, episode: 1), in: seasons).episode == nil,
                "the last regular season's finale is the end, not S0E1")
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 0, episode: 1), in: seasons).episode == nil,
                "a Special is not part of the run, so nothing follows it")
    }

    @Test("the episode after is unaired past the last aired one, and aired when that is unknown")
    func test_episodeAfter_aired() {
        let seasons = [season(1, 3)]
        let waiting = SeriesProgress.episode(after: EpisodeCoord(season: 1, episode: 2), in: seasons,
                                             lastAired: EpisodeCoord(season: 1, episode: 2))
        #expect(waiting == NextEpisode(episode: EpisodeCoord(season: 1, episode: 3), aired: false))
        #expect(SeriesProgress.episode(after: EpisodeCoord(season: 1, episode: 2), in: seasons).aired)
    }
}
