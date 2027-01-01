import Foundation
import Testing
@testable import DenKit

/// The sitting a Kid's episode limit counts, against one throwaway defaults suite per profile.
@Suite("Episode limit")
struct EpisodeLimitTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func profile() -> UserDefaults { UserDefaults(suiteName: "episode-limit-\(UUID())")! }

    private func at(minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    /// One episode watched from its start to its end.
    private func watch(_ episode: String, _ limit: EpisodeLimit, at now: Date) {
        limit.played(now: now)
        limit.finished(episode, play: UUID(), resumed: false, now: now)
    }

    @Test("the second finished episode reaches the limit, the first doesn't")
    func secondEpisode() {
        let limit = EpisodeLimit(profile())
        #expect(!limit.isReached(now: start), "nothing has played yet")
        watch("s1e1", limit, at: at(minutes: 20))
        #expect(!limit.isReached(now: at(minutes: 20)))
        limit.played(now: at(minutes: 30))
        #expect(!limit.isReached(now: at(minutes: 30)), "an episode under way doesn't count")
        limit.finished("s1e2", play: UUID(), resumed: false, now: at(minutes: 40))
        #expect(limit.isReached(now: at(minutes: 40)))
    }

    @Test("two hours without playing start the count over, a minute less doesn't")
    func twoHours() {
        let limit = EpisodeLimit(profile())
        watch("s1e1", limit, at: start)
        watch("s1e2", limit, at: start)
        #expect(limit.isReached(now: at(minutes: 119)))
        #expect(!limit.isReached(now: at(minutes: 120)))
        watch("s1e3", limit, at: at(minutes: 120))
        #expect(!limit.isReached(now: at(minutes: 120)), "the first of a new sitting")
        watch("s1e4", limit, at: at(minutes: 140))
        #expect(limit.isReached(now: at(minutes: 140)))
    }

    @Test("closing the app changes nothing")
    func restart() {
        let defaults = profile()
        watch("s1e1", EpisodeLimit(defaults), at: start)
        watch("s1e2", EpisodeLimit(defaults), at: start)
        #expect(EpisodeLimit(defaults).isReached(now: at(minutes: 1)))
    }

    @Test("a film between two episodes isn't counted, and keeps the sitting going")
    func filmInBetween() {
        let limit = EpisodeLimit(profile())
        watch("s1e1", limit, at: start)
        for minutes in stride(from: 10.0, through: 130, by: 10) { limit.played(now: at(minutes: minutes)) }
        #expect(!limit.isReached(now: at(minutes: 130)), "the film is no episode")
        watch("s1e2", limit, at: at(minutes: 150))
        #expect(limit.isReached(now: at(minutes: 150)), "and was no break either")
    }

    @Test("skipping around in an episode, or coming back to its end, counts it once; watching it again counts again")
    func countsAnEpisodeOnce() {
        let limit = EpisodeLimit(profile())
        let play = UUID()
        limit.finished("s1e1", play: play, resumed: false, now: start)
        limit.finished("s1e1", play: play, resumed: false, now: start)
        limit.finished("s1e1", play: UUID(), resumed: true, now: start)
        #expect(!limit.isReached(now: start))
        limit.finished("s1e1", play: UUID(), resumed: false, now: start)
        #expect(limit.isReached(now: start))
    }

    @Test("the Owner PIN allows two more, and then it stops again")
    func allowMore() {
        let defaults = profile()
        let limit = EpisodeLimit(defaults)
        watch("s1e1", limit, at: start)
        watch("s1e2", limit, at: start)
        limit.allowMore(now: start)
        #expect(!EpisodeLimit(defaults).isReached(now: start), "also after a restart")
        watch("s1e3", limit, at: start)
        #expect(!limit.isReached(now: start))
        watch("s1e4", limit, at: start)
        #expect(limit.isReached(now: start))
    }

    @Test("on unless turned off, and off it neither stops nor counts")
    func setting() {
        let defaults = profile()
        let limit = EpisodeLimit(defaults)
        #expect(limit.isOn)
        watch("s1e1", limit, at: start)
        watch("s1e2", limit, at: start)
        defaults.set(false, forKey: EpisodeLimit.settingKey)
        #expect(!limit.isReached(now: start))

        let other = profile()
        other.set(false, forKey: EpisodeLimit.settingKey)
        watch("s1e1", EpisodeLimit(other), at: start)
        watch("s1e2", EpisodeLimit(other), at: start)
        other.set(true, forKey: EpisodeLimit.settingKey)
        #expect(!EpisodeLimit(other).isReached(now: start), "what played while it was off is not held against the Kid")
    }

    @Test("one profile's episodes don't count for another")
    func otherProfile() {
        let first = EpisodeLimit(profile()), second = EpisodeLimit(profile())
        watch("s1e1", first, at: start)
        watch("s1e2", first, at: start)
        #expect(first.isReached(now: start) && !second.isReached(now: start))
    }

    @Test("a clock that was ahead doesn't hold the limit for good")
    func clockAhead() {
        let limit = EpisodeLimit(profile())
        watch("s1e1", limit, at: at(minutes: 60 * 24 * 365))
        watch("s1e2", limit, at: at(minutes: 60 * 24 * 365))
        #expect(!limit.isReached(now: start))
    }

    @Test("episodes of a series are limited; films, trailers and live channels are not")
    func whatIsAnEpisode() {
        func addon(_ type: String) -> AddonVideoIdentity {
            AddonVideoIdentity(content: AddonContentIdentity(namespace: "addon:x", type: type, id: "1"), id: "1:1:1")
        }
        #expect(EpisodeLimit.isEpisode(MediaIdentifier(1, .tv), addon: nil, isLive: false))
        #expect(!EpisodeLimit.isEpisode(MediaIdentifier(1, .movie), addon: nil, isLive: false))
        #expect(!EpisodeLimit.isEpisode(nil, addon: nil, isLive: false), "a trailer names no title")
        #expect(EpisodeLimit.isEpisode(nil, addon: addon("series"), isLive: false))
        #expect(!EpisodeLimit.isEpisode(nil, addon: addon("movie"), isLive: false))
        #expect(!EpisodeLimit.isEpisode(nil, addon: addon("tv"), isLive: true))
    }

    @Test("neither key is one the profile syncs")
    func staysOnTheDevice() {
        #expect(ProfilePreferenceSchema.keySet.isDisjoint(with: [EpisodeLimit.settingKey, EpisodeLimit.sittingKey]))
    }
}
