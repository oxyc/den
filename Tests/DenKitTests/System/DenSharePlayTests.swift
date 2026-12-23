import AVFoundation
import Combine
import Foundation
import Testing
@testable import DenKit

@MainActor
private final class FakeSharePlaySession: SharePlaySession {
    var activity: DenWatchActivity
    let activitySubject = PassthroughSubject<DenWatchActivity, Never>()
    let invalidation = PassthroughSubject<Void, Never>()
    private(set) var coordinated: [AVPlayer] = []
    private(set) var joined = false
    private(set) var left = false

    init(_ activity: DenWatchActivity) { self.activity = activity }

    var activityUpdates: AnyPublisher<DenWatchActivity, Never> { activitySubject.eraseToAnyPublisher() }
    var invalidations: AnyPublisher<Void, Never> { invalidation.eraseToAnyPublisher() }
    func join() { joined = true }
    func leave() { left = true }
    func coordinate(_ player: AVPlayer) { coordinated.append(player) }
    func setActivity(_ activity: DenWatchActivity) { self.activity = activity }
}

@MainActor
@Suite("SharePlay centre")
struct DenSharePlayTests {
    private let movie = DenWatchActivity(tmdbID: 550, mediaType: "movie", title: "Example")

    @Test("the wire payload keeps the tvOS shape and round-trips")
    func payloadShape() throws {
        let activity = DenWatchActivity(
            tmdbID: 1396, mediaType: "tv", title: "Series", episodeTitle: "Pilot", season: 2, episode: 3
        )
        let data = try JSONEncoder().encode(activity)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["tmdbID", "mediaType", "title", "episodeTitle", "season", "episode"])
        #expect(try JSONDecoder().decode(DenWatchActivity.self, from: data) == activity)

        // A payload a tvOS build already sent must still decode.
        let sent = Data(#"{"tmdbID":550,"mediaType":"movie","title":"Example"}"#.utf8)
        #expect(try JSONDecoder().decode(DenWatchActivity.self, from: sent) == movie)
    }

    @Test("the fallback link and episode coordinate come from the same fields")
    func fallbackAndEpisode() async throws {
        let tvActivity = DenWatchActivity(identifier: MediaIdentifier(1396, .tv), title: "A&id=2 / Å",
                                          episode: EpisodeCoord(season: 2, episode: 3))
        let fallback = try #require(await tvActivity.metadata.fallbackURL)
        #expect(DenContentLink.parse(fallback) == .media(MediaIdentifier(1396, .tv), title: "A&id=2 / Å"))
        #expect(tvActivity.episodeCoordinate == EpisodeCoord(season: 2, episode: 3))
        #expect(DenWatchActivity(tmdbID: 1396, mediaType: "tv", title: "S", season: 2).episodeCoordinate == nil)
        #expect(DenWatchActivity(tmdbID: 550, mediaType: "movie", title: "M", season: 2, episode: 3)
            .episodeCoordinate == nil)
    }

    @Test("every player the engine publishes is coordinated, including swaps")
    func coordinatesEverySwap() {
        let center = DenSharePlayCenter()
        let session = FakeSharePlaySession(movie)
        center.adopt(session)
        let players = CurrentValueSubject<AVPlayer?, Never>(nil)
        let follow = center.follow(players.eraseToAnyPublisher())
        let native = AVPlayer(), swapped = AVPlayer()

        players.send(native)
        players.send(nil)
        players.send(swapped)

        #expect(session.coordinated == [native, swapped])
        follow.cancel()
    }

    @Test("a session adopted after playback began coordinates the live player")
    func lateSessionCoordinatesLivePlayer() {
        let center = DenSharePlayCenter()
        let live = AVPlayer()
        let follow = center.follow(Just<AVPlayer?>(live).eraseToAnyPublisher())
        let session = FakeSharePlaySession(movie)

        center.adopt(session)

        #expect(session.joined)
        #expect(center.activity == movie)
        #expect(session.coordinated == [live])
        follow.cancel()
    }

    @Test("an invalidated session is dropped and stops coordinating")
    func invalidationDropsSession() {
        let center = DenSharePlayCenter()
        let session = FakeSharePlaySession(movie)
        center.adopt(session)
        let players = PassthroughSubject<AVPlayer?, Never>()
        let follow = center.follow(players.eraseToAnyPublisher())

        session.invalidation.send()
        players.send(AVPlayer())

        #expect(center.session == nil)
        #expect(center.activity == nil)
        #expect(session.coordinated.isEmpty)
        follow.cancel()
    }

    @Test("a stale invalidation does not clear the session that replaced it")
    func staleInvalidationKeepsReplacement() {
        let center = DenSharePlayCenter()
        let first = FakeSharePlaySession(movie)
        let second = FakeSharePlaySession(DenWatchActivity(tmdbID: 680, mediaType: "movie", title: "Other"))
        center.adopt(first)
        center.adopt(second)

        first.invalidation.send()

        #expect(first.left)
        #expect(center.session === second)
        #expect(center.activity?.tmdbID == 680)
    }

    @Test("a session activity change is published")
    func activityUpdatesPublish() {
        let center = DenSharePlayCenter()
        let session = FakeSharePlaySession(movie)
        center.adopt(session)

        let next = DenWatchActivity(tmdbID: 1396, mediaType: "tv", title: "Series", season: 1, episode: 2)
        session.activitySubject.send(next)

        #expect(center.activity == next)
    }

    @Test("cancelling a superseded follower leaves its replacement coordinating")
    func supersededFollowerCancel() async {
        let center = DenSharePlayCenter()
        let session = FakeSharePlaySession(movie)
        center.adopt(session)
        let oldPlayers = PassthroughSubject<AVPlayer?, Never>()
        let newPlayers = PassthroughSubject<AVPlayer?, Never>()
        let old = center.follow(oldPlayers.eraseToAnyPublisher())
        let replacement = center.follow(newPlayers.eraseToAnyPublisher())

        old.cancel()
        await Task.yield()
        await Task.yield()
        let current = AVPlayer()
        newPlayers.send(current)
        oldPlayers.send(AVPlayer())

        #expect(session.coordinated == [current])
        replacement.cancel()
    }

    @Test("a cancelled follower is no longer coordinated with a later session")
    func cancelledFollowerForgotten() async {
        let center = DenSharePlayCenter()
        let live = AVPlayer()
        let follow = center.follow(Just<AVPlayer?>(live).eraseToAnyPublisher())
        follow.cancel()
        await Task.yield()
        await Task.yield()
        let session = FakeSharePlaySession(movie)

        center.adopt(session)

        #expect(session.coordinated.isEmpty)
    }

    @Test("the activity handler sees each activity of the joined session")
    func handlerReceivesActivities() async {
        let center = DenSharePlayCenter()
        var seen: [DenWatchActivity] = []
        center.start { activity, _ in seen.append(activity) }
        let session = FakeSharePlaySession(movie)

        center.adopt(session)
        let next = DenWatchActivity(tmdbID: 680, mediaType: "movie", title: "Other")
        session.activity = next
        session.activitySubject.send(next)
        for _ in 0..<5 { await Task.yield() }

        #expect(seen == [movie, next])
    }

    @Test("a replacement session owns authority against a late leave")
    func replacementOwnsAuthority() {
        var authority = SharePlaySessionAuthority()
        let first = authority.replace()
        let replacement = authority.replace()
        #expect(!authority.owns(first))
        #expect(authority.owns(replacement))

        authority.retire(first)
        #expect(authority.owns(replacement), "a stale leave must not clear its replacement")
        authority.retire(replacement)
        #expect(authority.current == nil)
    }
}
