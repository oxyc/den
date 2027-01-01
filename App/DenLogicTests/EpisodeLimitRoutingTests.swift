import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

/// A Kid's episode limit where plays start (`Router`) and where they are counted (the player's saved position).
@MainActor
@Suite("Episode limit routing")
struct EpisodeLimitRoutingTests {
    private let series = MediaIdentifier(65495, .tv)

    private func episode(_ number: Int, auto: Bool = false) -> PlayRoute {
        PlayRoute(candidates: [URL(string: "https://a/\(number)")!], mediaID: series, seasonNumber: 1,
                  episodeNumber: number, isAutoAdvance: auto)
    }

    private func session(_ mode: ProfileMode) -> ProfileSession {
        let defaults = UserDefaults(suiteName: "episode-limit-\(UUID())")!
        let trackers = WatchSync([])
        return ProfileSession(
            identity: ProfileIdentity(rawValue: "\(mode)"), mode: mode,
            store: ExistingProfileStore(library: LibraryModel(store: InMemoryLibraryStore()),
                                        episodeProgress: EpisodeProgressStore(defaults: defaults),
                                        watchSync: trackers, pushOutbox: PushOutbox(sync: trackers, requireJournal: true)),
            preferences: UserPreferences(defaults: defaults))
    }

    private func router(for profile: ProfileSession) -> Router {
        let router = Router()
        router.episodeLimitReached = { profile.episodeLimit?.isReached() == true }
        return router
    }

    /// Play `route` to `fraction` of its length the way the player saves it, then close the player.
    private func watch(_ route: PlayRoute, to fraction: Double = 1, by profile: ProfileSession, on router: Router,
                       next: PlayRoute? = nil) {
        save(route, at: fraction, by: profile)
        if let next { router.queueAutoAdvance(next) }
        router.playRoute = nil
        router.playerClosed(route.id)
    }

    private func save(_ route: PlayRoute, at fraction: Double, credits: TimeInterval? = nil, by profile: ProfileSession) {
        let model = PlayerModel(candidates: route.candidates)
        model.sourceEverPlayed = true
        if let credits {
            model.skipSegments = SkipSegments([.outro: SkipSegment(kind: .outro, start: credits, end: 1_200)])
        }
        model.progress = PlaybackProgress(time: 1_200 * fraction, duration: 1_200)
        let view = PlayerView(candidates: route.candidates, startAt: route.startAt, routeID: route.id,
                              mediaID: route.mediaID, seasonNumber: route.seasonNumber, episodeNumber: route.episodeNumber)
        view.persistProgress(model: model, target: PlaybackProgressTarget(profile))
    }

    @Test("after the second episode the next one neither starts by itself nor by hand")
    func stopsAfterTwo() {
        let kid = session(.kid), router = router(for: kid)
        let first = episode(1), second = episode(2, auto: true)
        router.play(first)
        watch(first, by: kid, on: router, next: second)
        #expect(router.playRoute?.id == second.id, "the second starts by itself")
        watch(second, by: kid, on: router, next: episode(3, auto: true))
        #expect(router.playRoute == nil && router.limitedPlay?.episodeNumber == 3)

        router.leaveLimitedPlay()
        #expect(router.limitedPlay == nil && router.selection == AppTab.home.rawValue)
        router.play(episode(3))
        #expect(router.playRoute == nil && router.limitedPlay?.episodeNumber == 3)
    }

    @Test("an episode left half-way isn't counted, and a film still plays at the limit")
    func countsFinishedEpisodesOnly() {
        let kid = session(.kid), router = router(for: kid)
        for (number, fraction) in [(1, 0.5), (2, 1), (3, 0.9)] {
            let route = episode(number)
            router.play(route)
            #expect(router.playRoute?.id == route.id)
            watch(route, to: fraction, by: kid, on: router)
        }
        let last = episode(4)
        router.play(last)
        watch(last, by: kid, on: router)
        router.play(episode(5))
        #expect(router.limitedPlay != nil)
        router.leaveLimitedPlay()

        let film = PlayRoute(candidates: [URL(string: "https://a/film")!], mediaID: MediaIdentifier(550, .movie))
        router.play(film)
        #expect(router.playRoute?.id == film.id)
    }

    @Test("an episode left at its credits is counted: the next one starts from there")
    func countsFromTheCredits() {
        let kid = session(.kid)
        for number in 1...2 { save(episode(number), at: 0.9, by: kid) }
        #expect(kid.episodeLimit?.isReached() == false)
        for number in 1...2 { save(episode(number), at: 0.9, credits: 1_060, by: kid) }
        #expect(kid.episodeLimit?.isReached() == true)
    }

    @Test("the Owner PIN's two more start with the episode that was stopped, once the message has closed")
    func allowMore() {
        let kid = session(.kid), router = router(for: kid)
        reachLimit(kid)
        router.play(episode(3))
        kid.episodeLimit?.allowMore()
        router.resumeLimitedPlay()
        #expect(router.limitedPlay == nil && router.playRoute == nil, "the message closes first")
        router.advanceIfPending()
        #expect(router.playRoute?.episodeNumber == 3)
    }

    @Test("an episode sent from another device is refused, and what is playing plays on")
    func remotePlayLeavesTheRunningEpisode() async throws {
        let kid = session(.kid), router = router(for: kid)
        let running = episode(2)
        router.play(running)
        reachLimit(kid)   // the running episode has just been counted, in its last minutes

        let posted = Mutex<[String]>([])
        let request = String(repeating: "a", count: 32)
        let results = PlayResults(post: { _, sealed in posted.withLock { $0.append(sealed) } })
        var pushed = episode(3)
        pushed.results = results.reporter(for: request)
        router.play(pushed)

        #expect(router.playRoute?.id == running.id && router.limitedPlay == nil)
        await pushed.results?.delivered()
        let sent = posted.withLock { $0 }.compactMap { PlayResultCodec.open($0, forRequest: request) }
        #expect(sent.map(\.reason) == [.notAllowed])
    }

    @Test("turned off, or for another profile, nothing is stopped")
    func settingOffAndOtherProfiles() {
        let kid = session(.kid)
        kid.preferences.storageDefaults.set(false, forKey: EpisodeLimit.settingKey)
        for profile in [kid, session(.owner), session(.visitor)] {
            let router = router(for: profile)
            for number in 1...4 {
                let route = episode(number)
                router.play(route)
                #expect(router.playRoute?.id == route.id)
                watch(route, by: profile, on: router)
            }
        }
    }

    @Test("a profile switch drops the message")
    func profileSwitch() {
        let kid = session(.kid), router = router(for: kid)
        reachLimit(kid)
        router.play(episode(3))
        #expect(router.limitedPlay != nil)
        router.resetForProfileSwitch()
        #expect(router.limitedPlay == nil)
    }

    private func reachLimit(_ kid: ProfileSession) {
        for number in 1...EpisodeLimit.episodes { save(episode(number), at: 1, by: kid) }
        #expect(kid.episodeLimit?.isReached() == true)
    }
}
