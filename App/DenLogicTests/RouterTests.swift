import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
private func authorize(_ router: Router, mode: ProfileMode = .owner, runtime: String = "runtime",
                       persistentKid: Bool = false, kidSettingsAuthorized: Bool = true) {
    router.setSettingsAuthority(.init(
        runtimeAuthorityID: runtime, mode: mode, isPersistentKid: persistentKid,
        kidSettingsAuthorized: kidSettingsAuthorized
    ))
}

/// Fast, headless tests for app-layer logic (deep-link routing) — `@testable import Den`
/// against the live models, no simulator app launch. This is the home for model/state
/// tests that used to require a slow XCUITest.
@MainActor
@Suite("Router deep links")
struct RouterTests {
    @Test("den://media/<type>/<id> opens detail in Home")
    func test_media() {
        let router = Router()
        #expect(router.handle(URL(string: "den://media/movie/550")!))
        #expect(router.selection == AppTab.home.rawValue)
        #expect(!router.homePath.isEmpty)
    }

    @Test("a title pushed from its card hands that card to its page, and to no other title's")
    func test_openedCard() {
        let router = Router()
        let card = MediaItem(identifier: MediaIdentifier(550, .movie), title: "Fight Club", overview: "",
                             posterPath: "/p.jpg", backdropPath: "/b.jpg", voteAverage: 8, releaseDate: nil)
        router.push(card)
        #expect(router.homePath.count == 1)
        #expect(router.openedCard(for: card.identifier) == card)
        #expect(router.openedCard(for: MediaIdentifier(551, .movie)) == nil)
        // A link has no card: the page it opens shows the plain spinner.
        #expect(router.handle(URL(string: "den://media/movie/680")!))
        #expect(router.openedCard(for: MediaIdentifier(680, .movie)) == nil)
    }

    @Test("canonical producers and legacy query links reach the same tvOS policy-gated route")
    func test_mediaProducerParity() throws {
        let identifier = MediaIdentifier(550, .movie)
        let produced = try #require(DenContentLink.mediaURL(identifier, title: "A&id=2 / Å"))
        for url in [produced, URL(string: "den://media?type=movie&id=550&title=Legacy")!] {
            let router = Router()
            #expect(router.handle(url))
            #expect(router.selection == AppTab.home.rawValue)
            #expect(router.homePath.count == 1)
        }
    }

    @Test("tvOS SharePlay fallback uses the canonical cross-client media contract")
    func test_sharePlayFallback() async throws {
        let identifier = MediaIdentifier(550, .movie)
        let metadata = await DenWatchActivity(
            tmdbID: 550, mediaType: "movie", title: "A&id=2 / Å",
            episodeTitle: nil, season: nil, episode: nil
        ).metadata
        let fallback = try #require(metadata.fallbackURL)

        #expect(DenContentLink.parse(fallback) == .media(identifier, title: "A&id=2 / Å"))
    }

    @Test("ambiguous and overflowing media links do not mutate tvOS navigation")
    func test_malformedMedia() {
        for raw in [
            "den://media?type=movie&id=1&id=2",
            "den://media/movie/550?id=1",
            "den://media?type=movie&id=999999999999999999999999999999",
        ] {
            let router = Router()
            #expect(!router.handle(URL(string: raw)!))
            #expect(router.homePath.isEmpty)
        }
    }

    @Test("den://settings/<sub> selects Settings + pushes the sub-screen")
    func test_settings() {
        let router = Router()
        authorize(router)
        #expect(router.handle(URL(string: "den://settings/plugins")!))
        #expect(router.selection == Router.settingsTag)
        #expect(!router.settingsPath.isEmpty)
        #expect(!router.handle(URL(string: "den://settings/bogus")!))   // unknown sub-screen
    }

    @Test("den://service/<id> lands on a content tab, not wherever we happened to be")
    func test_service() {
        let router = Router()
        // Fired from Settings: `push` targets the CURRENT tab, so without switching tabs first the route
        // landed on Home's stack while Settings stayed on screen and nothing appeared to happen.
        router.selection = Router.settingsTag
        #expect(router.handle(URL(string: "den://service/8")!))
        #expect(router.selection == AppTab.home.rawValue)
        #expect(router.homePath.count == 1)
        #expect(!router.handle(URL(string: "den://service/notanumber")!))
        #expect(!router.handle(URL(string: "den://service")!))
    }

    @Test("den://play/<kind> presents the immersive player")
    func test_play() {
        let router = Router()
        #expect(router.handle(URL(string: "den://play/mp4")!))
        #expect(router.playRoute?.candidates == SampleMedia.mp4.map { [$0] })
    }

    @Test("the UI-test trailer provider resolves the bundled MP4 inline")
    func test_mockTrailerUsesBundledMP4() async throws {
        let sample = try #require(SampleMedia.mp4)
        let resolved = await MockTrailerProvider().resolve(MediaIdentifier(550, .movie), tmdbKey: nil)
        #expect(resolved == .inline([sample]))
    }

    /// `fullScreenCover(item:)` won't swap a live presentation, so a play mid-episode closes the player
    /// and the new route comes up once it has torn down.
    @Test("a play while a player is up closes it, then presents the new route")
    func test_playWhilePlaying() {
        let router = Router()
        let first = PlayRoute(candidates: [URL(string: "https://a/1")!])
        let second = PlayRoute(candidates: [URL(string: "https://a/2")!])
        router.play(first)
        router.play(second)
        #expect(router.playRoute == nil, "the live player is closed first")
        router.advanceIfPending()   // the closing player's onDisappear
        #expect(router.playRoute?.id == second.id)
        #expect(router.consecutiveAutoAdvances == 0, "a manual play is not an auto-advance")
        router.advanceIfPending()
        #expect(router.playRoute?.id == second.id, "nothing further was queued")
    }

    /// The cover can be removed with its presenter (the shell swapped for the profile unlock screen) without
    /// SwiftUI clearing the binding. Left set, the returning shell presented the ended play again, from the
    /// route's start position and its first candidate.
    @Test("a player torn down with its presenter is not presented again when the shell returns")
    func test_tornDownPlayerIsNotRepresented() {
        let router = Router()
        let route = PlayRoute(candidates: [URL(string: "https://a/remux")!, URL(string: "https://a/grym")!],
                              mediaID: MediaIdentifier(65057, .movie))
        router.play(route)
        #expect(router.playRoute?.id == route.id)

        router.playerClosed(route.id)   // the torn-down player's onDisappear

        #expect(router.playRoute == nil, "the ended play must not come back when the tabs are rebuilt")
    }

    @Test("a closing player leaves a route published after it was dismissed alone")
    func test_closingPlayerKeepsANewerRoute() {
        let router = Router()
        let old = PlayRoute(candidates: [URL(string: "https://a/1")!])
        let newer = PlayRoute(candidates: [URL(string: "https://a/2")!])
        router.play(old)
        router.playRoute = nil          // Menu: SwiftUI clears the binding as the cover dismisses
        router.play(newer)              // a play pressed before the old cover's onDisappear arrived

        router.playerClosed(old.id)

        #expect(router.playRoute?.id == newer.id)
    }

    @Test("a duplicate remote activation cannot tear down a player while it is presenting")
    func test_duplicatePlayIsIgnored() {
        let router = Router()
        let id = MediaIdentifier(1399, .tv)
        let url = URL(string: "https://a/episode")!
        let first = PlayRoute(candidates: [url], mediaID: id, seasonNumber: 1, episodeNumber: 2)
        let duplicate = PlayRoute(candidates: [url], mediaID: id, seasonNumber: 1, episodeNumber: 2)

        router.play(first)
        router.play(duplicate)

        #expect(router.playRoute?.id == first.id)
        router.advanceIfPending()
        #expect(router.playRoute?.id == first.id, "the duplicate did not queue a replacement")
    }

    @Test("a play the parental limit stops waits for Unlock instead of presenting; Cancel drops it")
    func test_parentalGateHoldsPlay() async throws {
        let router = Router()
        let blocked = MediaIdentifier(550, .tv)
        final class Asked { var ids: [MediaIdentifier] = [] }
        let asked = Asked()
        router.parentalGate = { id in asked.ids.append(id); return id == blocked }

        router.play(PlayRoute(candidates: [URL(string: "https://a/1")!], mediaID: blocked, seasonNumber: 1, episodeNumber: 2))
        await router.gateCheck?.value
        #expect(router.playRoute == nil && router.blockedPlay != nil, "an episode of a blocked series doesn't play")
        router.resumeBlockedPlay()
        #expect(router.playRoute?.mediaID == blocked && router.blockedPlay == nil, "Unlock plays the held route")

        router.playRoute = nil
        router.play(PlayRoute(candidates: [URL(string: "https://a/2")!], mediaID: blocked))
        await router.gateCheck?.value
        #expect(router.blockedPlay != nil)
        router.cancelBlockedPlay()
        #expect(router.blockedPlay == nil && router.playRoute == nil, "Cancel drops it")

        let allowed = MediaIdentifier(551, .movie)
        router.play(PlayRoute(candidates: [URL(string: "https://a/3")!], mediaID: allowed))
        await router.gateCheck?.value
        #expect(router.playRoute?.mediaID == allowed)
        #expect(asked.ids == [blocked, blocked, allowed])
    }

    @Test("an auto-advance to the next episode passes the parental limit, and waits for Unlock when it's blocked")
    func test_parentalGateOnAutoAdvance() async throws {
        let router = Router()
        let series = MediaIdentifier(1399, .tv)
        final class Gate { var blocked = false }
        let gate = Gate()
        router.parentalGate = { _ in gate.blocked }

        let next = PlayRoute(candidates: [URL(string: "https://a/2")!], mediaID: series, seasonNumber: 1, episodeNumber: 2,
                             isAutoAdvance: true)
        router.queueAutoAdvance(next)
        router.advanceIfPending()
        await router.gateCheck?.value
        #expect(router.playRoute?.id == next.id && router.consecutiveAutoAdvances == 1)

        router.playRoute = nil
        gate.blocked = true
        let blockedNext = PlayRoute(candidates: [URL(string: "https://a/3")!], mediaID: series, seasonNumber: 1, episodeNumber: 3)
        router.queueAutoAdvance(blockedNext)
        router.advanceIfPending()
        await router.gateCheck?.value
        #expect(router.playRoute == nil && router.blockedPlay?.id == blockedNext.id, "the next episode doesn't start")
    }

    @Test("a second play of a title while its parental check runs is ignored; once it's done, a new play checks again")
    func test_parentalGateIgnoresSecondPlay() async throws {
        let router = Router()
        let id = MediaIdentifier(550, .movie)
        let gate = HeldGate<Void>()
        router.parentalGate = { _ in
            await gate.hold()
            return false
        }

        let first = PlayRoute(candidates: [URL(string: "https://a/1")!], mediaID: id)
        router.play(first)
        let firstCheck = router.gateCheck
        await gate.arrival()
        router.play(PlayRoute(candidates: [URL(string: "https://a/2")!], mediaID: id))
        gate.release(())
        await firstCheck?.value
        #expect(router.playRoute?.id == first.id, "the first play is the one presented")
        #expect(gate.calls == 1, "the second press didn't start another check")

        router.playRoute = nil
        let later = PlayRoute(candidates: [URL(string: "https://a/3")!], mediaID: id)
        router.play(later)
        await gate.arrival()
        #expect(gate.calls == 2, "a play after the check finished is checked again")
        gate.release(())
        await router.gateCheck?.value
        #expect(router.playRoute?.id == later.id)
    }

    @Test("a deep-linked sample, which names no title, plays without asking the parental limit")
    func test_parentalGateSkipsUntitledPlay() {
        let router = Router()
        router.parentalGate = { _ in true }
        #expect(router.handle(URL(string: "den://play/mp4")!))
        #expect(router.playRoute?.candidates == SampleMedia.mp4.map { [$0] })
    }

    @Test("a trailer carries its title through the playback gate without becoming progress media")
    func test_parentalGateChecksTrailerSubject() async throws {
        let router = Router()
        let title = MediaIdentifier(550, .movie)
        var asked: MediaIdentifier?
        router.parentalGate = { asked = $0; return true }

        router.play(PlayRoute(candidates: [URL(string: "https://a/trailer")!], title: "Trailer",
                              contentPolicyID: title))
        await router.gateCheck?.value

        #expect(asked == title)
        #expect(router.blockedPlay?.mediaID == nil, "trailers must not write feature progress")
        #expect(router.blockedPlay?.policySubjectID == title)
        #expect(router.playRoute == nil)
    }

    @Test("direct title links are admitted asynchronously by the active profile policy")
    func test_contentPolicyOnDirectLinks() async throws {
        let router = Router()
        let blocked = MediaIdentifier(550, .movie)
        router.parentalGate = { $0 == blocked }

        var checks: [Task<Void, Never>] = []
        for link in ["den://media/movie/550", "den://sources/movie/550", "den://season/tv/1399/1"] {
            #expect(router.handle(URL(string: link)!))
            if let check = router.gateCheck { checks.append(check) }
        }
        for check in checks { await check.value }

        #expect(router.homePath.count == 1, "the blocked detail and Sources links publish no destination")
        #expect(router.selection == AppTab.home.rawValue)
    }

    @Test("a profile switch clears navigation, playback and queued profile state")
    func test_profileSwitchReset() {
        let router = Router()
        router.homePath.append(MediaIdentifier(550, .movie))
        router.settingsPath.append(SettingsRoute.plugins)
        router.pendingSearch = "owner query"
        router.play(PlayRoute(candidates: [URL(string: "https://a/1")!]))
        router.queueAutoAdvance(PlayRoute(candidates: [URL(string: "https://a/2")!]))
        router.selection = Router.profilesTag

        router.resetForProfileSwitch()

        #expect(router.selection == AppTab.home.rawValue)
        #expect(router.homePath.isEmpty && router.settingsPath.isEmpty)
        #expect(router.pendingSearch == nil && router.playRoute == nil && router.blockedPlay == nil)
        router.advanceIfPending()
        #expect(router.playRoute == nil, "the previous profile's queued episode is gone")
    }

    @Test("profile switch preparation tears down old work while cleanup errors remain visible")
    func test_profileSwitchPreparationKeepsSwitcherVisible() {
        let router = Router()
        router.homePath.append(MediaIdentifier(550, .movie))
        router.pendingSearch = "visitor query"
        router.play(PlayRoute(candidates: [URL(string: "https://a/1")!]))
        router.selection = Router.profilesTag

        router.prepareForProfileSwitch()

        #expect(router.selection == Router.profilesTag)
        #expect(router.homePath.isEmpty)
        #expect(router.pendingSearch == nil && router.playRoute == nil)

        router.completeProfileSwitch()
        #expect(router.selection == AppTab.home.rawValue)
    }

    @Test("late parental checks cannot publish play state after a profile switch")
    func test_profileSwitchFencesParentalChecks() async throws {
        let gate = HeldGate<Bool>()
        let router = Router()
        router.parentalGate = { _ in await gate.hold() }
        let id = MediaIdentifier(550, .movie)

        router.play(PlayRoute(candidates: [URL(string: "https://a/1")!], mediaID: id))
        await gate.arrival()
        router.resetForProfileSwitch()
        gate.release(true)
        await router.gateCheck?.value
        #expect(router.playRoute == nil && router.blockedPlay == nil)

        let next = PlayRoute(candidates: [URL(string: "https://a/2")!], mediaID: id)
        router.queueAutoAdvance(next)
        router.advanceIfPending()
        await gate.arrival()
        router.resetForProfileSwitch()
        gate.release(false)
        await router.gateCheck?.value
        #expect(router.playRoute == nil && router.blockedPlay == nil)
    }

    /// A parental gate that holds each check until the test answers it, and tells the test when one arrives.
    @MainActor
    final class HeldGate<Answer: Sendable> {
        private(set) var calls = 0
        private var held: CheckedContinuation<Answer, Never>?
        private var arrived: CheckedContinuation<Void, Never>?

        func hold() async -> Answer {
            calls += 1
            return await withCheckedContinuation { continuation in
                held = continuation
                arrived?.resume()
                arrived = nil
            }
        }

        /// Returns once a check is being held.
        func arrival() async {
            if held != nil { return }
            await withCheckedContinuation { arrived = $0 }
        }

        func release(_ answer: Answer) {
            held?.resume(returning: answer)
            held = nil
        }
    }

    @Test("a remote play starts the episode it names, else Continue's pick, else S1E1")
    func test_remoteEpisode() {
        let continuing = EpisodeCoord(season: 3, episode: 2)
        #expect(AppModel.remoteEpisode(season: 2, episode: 5, continuing: continuing, seasons: [], lastAired: nil) == (2, 5))
        #expect(AppModel.remoteEpisode(season: nil, episode: nil, continuing: continuing, seasons: [],
                                       lastAired: nil) == (3, 2))
        #expect(AppModel.remoteEpisode(season: nil, episode: nil, continuing: nil, seasons: [], lastAired: nil) == (1, 1))
    }

    @Test("den://tab/<name> selects the tab; search carries the query")
    func test_tabAndSearch() {
        let router = Router()
        #expect(router.handle(URL(string: "den://tab/movies")!))
        #expect(router.selection == AppTab.movies.rawValue)
        #expect(router.handle(URL(string: "den://search/heat")!))
        #expect(router.selection == AppTab.search.rawValue)
        #expect(router.pendingSearch == "heat")
    }

    @Test("unknown scheme/host is ignored")
    func test_unknown() {
        let router = Router()
        #expect(!router.handle(URL(string: "https://example.com")!))
        #expect(!router.handle(URL(string: "den://bogus/x")!))
    }
}
