import Foundation
import Testing
@testable import DenKit

/// Small public value types are easy to overlook because their behavior is consumed mostly by the app target.
/// These tests keep their wire/display contracts pinned in the package that owns them.
@Suite("Public DenKit value contracts")
struct PublicContractCoverageTests {
    private let title = WireTitle(type: .movie, id: 550)

    private func record(_ id: Int, reaction: Reaction?, status: WatchStatus = .watchlist,
                        deleted: Bool = false) -> LibraryRecord {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        return LibraryRecord(id: MediaIdentifier(id, .movie), status: status, reaction: reaction,
                             isDeleted: deleted, addedAt: at, title: "Title \(id)", at: at)
    }

    @Test("taste profile classifies active reactions and watched titles")
    func tasteProfileBuilder() {
        let profile = TasteProfileBuilder.build(from: [
            record(1, reaction: .love),
            record(2, reaction: .like),
            record(3, reaction: .dislike),
            record(4, reaction: .seen),
            record(5, reaction: nil, status: .watched),
            record(6, reaction: .love, deleted: true),
        ], editableText: "Nordic mysteries")

        #expect(profile.liked == [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)])
        #expect(profile.disliked == [MediaIdentifier(3, .movie)])
        #expect(Set(profile.seen) == [MediaIdentifier(4, .movie), MediaIdentifier(5, .movie)])
        #expect(profile.excludeSet == Set(profile.disliked + profile.seen))
        #expect(profile.editableText == "Nordic mysteries")
        #expect(TasteProfile.empty == TasteProfile(liked: [], disliked: [], seen: []))
    }

    @Test("rating source labels and priority are stable")
    func ratingLabels() {
        #expect(RatingSource.allCases.map(\.displayName) == ["IMDb", "TMDB", "Rotten Tomatoes", "Metacritic"])
        #expect(RatingSource.allCases.map(\.shortName) == ["IMDb", "TMDB", "RT", "MC"])
        #expect(RatingSource.byPriority == RatingSource.allCases)
    }

    @Test("default player backend diagnostics are intentionally absent")
    func playerBackendDefaults() async {
        let backend = MinimalBackend()
        #expect(backend.telemetry() == nil)
        #expect(backend.stall == nil)
        #expect(backend.hasRenderedFirstFrame == nil)
        #expect(!backend.isSwitchingDecoder)
        #expect(backend.failure == nil)
        #expect(await backend.resync() == .succeeded)
        await backend.reopenAfterBackground()

        let telemetry = PlaybackTelemetry(engine: "test", bitrateMbps: 10, throughputMbps: 20,
                                          bufferSeconds: 3, droppedFrames: 4, producerRestarts: 5,
                                          avSyncGapMs: 6, audioBridging: true, softwareDecode: false)
        #expect(telemetry.engine == "test" && telemetry.bitrateMbps == 10 && telemetry.throughputMbps == 20)
        #expect(telemetry.bufferSeconds == 3 && telemetry.droppedFrames == 4 && telemetry.producerRestarts == 5)
        #expect(telemetry.avSyncGapMs == 6 && telemetry.audioBridging == true && telemetry.softwareDecode == false)
    }

    @Test("catalog mappings cover same-type, cross-type and unsupported cases")
    func catalogMappings() {
        #expect(GenreCatalog.equivalent(35, from: .movie, to: .movie) == 35)
        #expect(GenreCatalog.equivalent(35, from: .movie, to: .tv) == 35)
        #expect(GenreCatalog.equivalent(28, from: .movie, to: .tv) == 10759)
        #expect(GenreCatalog.equivalent(10765, from: .tv, to: .movie) == 878)
        #expect(GenreCatalog.equivalent(28, from: .movie, to: .person) == nil)
        #expect(ParentalRatings.level(certifications: ["US": "R", "FI": "K-18"], region: "fi") == 1)
        #expect(ParentalRatings.level(certifications: ["US": "PG", "GB": "R18"], region: "gb") == 2)
        #expect(ParentalRatings.level(certifications: [:], region: nil) == nil)
        // The legacy maturity ceiling, shared by the TV and the iPhone.
        #expect(ParentalRatings.isBlocked(certifications: ["US": "R"], region: nil, ceiling: "pg13"))
        #expect(!ParentalRatings.isBlocked(certifications: ["US": "R"], region: nil, ceiling: "r"))
        #expect(ParentalRatings.isBlocked(certifications: ["US": "PG", "FI": "K-18"], region: "FI", ceiling: "pg13"))
        #expect(ParentalRatings.isBlocked(certifications: ["US": "NC-17"], region: nil, ceiling: "r"))
        #expect(!ParentalRatings.isBlocked(certifications: ["US": "R"], region: nil, ceiling: nil))
        #expect(!ParentalRatings.isBlocked(certifications: ["US": "R"], region: nil, ceiling: "none"))
        #expect(!ParentalRatings.isBlocked(certifications: [:], region: "FI", ceiling: "pg13"), "unknown level admits")
        #expect(RecipeCatalog.exploreChips().first?.id == "romantic-comedy")
        #expect(RecipeCatalog.exploreChips().contains { $0.id == "pure-drama" })
    }

    @Test("library display cache projects card fields and identifies incomplete records")
    func libraryDisplayCache() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let complete = LibraryRecord(id: MediaIdentifier(7, .movie), addedAt: at, title: "Seven",
                                     posterPath: "/seven.jpg", year: 1995, genreIDs: [80], voteAverage: 8.4, at: at)
        #expect(complete.displayItem.title == "Seven")
        #expect(complete.displayItem.year == 1995)
        #expect(complete.displayItem.genreIDs == [80])
        #expect(!complete.needsDisplayRefresh)

        let incomplete = LibraryRecord(id: MediaIdentifier(8, .movie), addedAt: at, title: "Eight", at: at)
        #expect(incomplete.displayItem.voteAverage == 0)
        #expect(incomplete.displayItem.year == nil)
        #expect(incomplete.needsDisplayRefresh)
    }

    @Test("watch and receipt rows round-trip unknown fields without changing their identity")
    func newerWireRowsRoundTrip() throws {
        let stamp = WireStamp(t: 1_700_000_000_000, c: 2, d: "tv")
        let watch = WatchRow(title: title, season: 1, block: 0, seasonReset: stamp,
                             entries: ["1": .bool(true)], unknown: ["future": .string("kept")])
        let watchWire = WireRow.watch(watch)
        let decodedWatch = try JSONDecoder().decode(WireRow.self, from: JSONEncoder().encode(watchWire))
        #expect(decodedWatch == watchWire)
        #expect(decodedWatch.name == "wat:movie:550:1:0")

        let receipt = ReceiptRow(provider: "simkl", account: "me", target: "watchlist",
                                 entries: ["a": .number(1)], unknown: ["future": .bool(true)])
        let receiptWire = WireRow.receipt(receipt)
        let decodedReceipt = try JSONDecoder().decode(WireRow.self, from: JSONEncoder().encode(receiptWire))
        #expect(decodedReceipt == receiptWire)
        #expect(decodedReceipt.name == "snt:simkl:me:watchlist")

        let titleReceipt = WireRow.receipt(ReceiptRow(provider: "simkl", account: "me", target: "rec:movie:550",
                                                      entries: [:]))
        #expect(titleReceipt.name.hasPrefix("snt:simkl:me:t"))
    }

    @Test("remote playback pauses once for the newest live play")
    func remotePlaybackPause() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        var remote = RemotePlays()
        remote.saw([
            .init(device: "self", at: start.addingTimeInterval(30), seconds: 10),
            .init(device: "bedroom", at: start.addingTimeInterval(40), seconds: 20),
            .init(device: "bedroom", at: start.addingTimeInterval(80), seconds: 20),
            .init(device: "kitchen", at: start.addingTimeInterval(60), seconds: 30),
        ])
        var pause = RemotePlayPause(device: "self", since: start)
        let newest = pause.next(remote, now: start.addingTimeInterval(90))
        #expect(try #require(newest).device == "kitchen")
        #expect(pause.next(remote, now: start.addingTimeInterval(90)) == nil)
        #expect(pause.next(remote, now: start.addingTimeInterval(400)) == nil)
    }

    @Test("remote playback pauses only for the same title; an episode matches its series")
    func remotePlaybackPausesOnlyForSameTitle() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let series = MediaIdentifier(1396, .tv)
        let movie = MediaIdentifier(603, .movie)
        var other = RemotePlays()
        other.saw([.init(device: "bedroom", at: start + 10, identifier: movie, seconds: 20)])
        var watching = RemotePlayPause(device: "self", since: start, identifier: series)
        #expect(watching.next(other, now: start + 11) == nil)

        var handoff = RemotePlays()
        handoff.saw([.init(device: "bedroom", at: start + 10, identifier: series, season: 3, episode: 2, seconds: 20)])
        let sameSeries = watching.next(handoff, now: start + 11)
        #expect(try #require(sameSeries).device == "bedroom")

        var unnamed = RemotePlays()
        unnamed.saw([.init(device: "kitchen", at: start + 10, seconds: 20)])
        var untitled = RemotePlayPause(device: "self", since: start, identifier: series)
        let unknownTitle = untitled.next(unnamed, now: start + 11)
        #expect(try #require(unknownTitle).device == "kitchen")
    }

    @Test("a known-paused remote never interrupts local playback")
    func pausedRemoteDoesNotPauseLocalPlayback() {
        let start = Date(timeIntervalSince1970: 1_000)
        var remote = RemotePlays()
        remote.saw([
            .init(device: "bedroom", at: start + 10, seconds: 20),
            .init(device: "bedroom", at: start + 20, seconds: 20),
        ])
        var pause = RemotePlayPause(device: "self", since: start)
        #expect(pause.next(remote, now: start + 21) == nil)
    }

    @Test("remote playback retains exact coordinates, splits title changes, and expires")
    func exactRemotePlayback() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let series = MediaIdentifier(1396, .tv)
        var remote = RemotePlays()
        remote.saw([
            .init(device: "tv", at: start, identifier: series, season: 2, episode: 3),
            .init(device: "tv", at: start + 30, identifier: series, season: 2, episode: 3),
        ])
        let continuing = remote.exactPlays(now: start + 40)
        #expect(continuing.count == 1)
        let continued = try #require(continuing.first)
        #expect(continued.began == start)
        #expect(continued.last == start + 30)
        #expect(continued.identifier == series)
        #expect(continued.season == 2 && continued.episode == 3)

        remote.saw([.init(device: "tv", at: start + 50, identifier: series, season: 2, episode: 4)])
        let changing = remote.exactPlays(now: start + 60)
        #expect(changing.count == 1)
        let changed = try #require(changing.first)
        #expect(changed.began == start + 50, "a title-coordinate change is a new play even inside the time gap")
        #expect(changed.episode == 4)
        #expect(remote.exactPlays(now: start + 50 + RemotePlays.gap + 1).isEmpty)
        #expect(remote.exactControlPlays(now: start + 50 + RemotePlays.gap + 1).count == 1)
        #expect(remote.exactControlPlays(now: start + 50 + RemotePlays.controlRetention).count == 1)
        #expect(remote.exactControlPlays(now: start + 50 + RemotePlays.controlRetention + 1).isEmpty)

        var future = RemotePlays()
        future.saw([.init(
            device: "future", at: start + RemotePlays.futureTolerance,
            identifier: MediaIdentifier(550, .movie)
        )])
        #expect(future.exactControlPlays(now: start).count == 1,
                "ordinary HLC future skew is clamped to age zero")
        future.saw([.init(
            device: "too-future", at: start + RemotePlays.futureTolerance + 1,
            identifier: MediaIdentifier(603, .movie)
        )])
        #expect(future.exactControlPlays(now: start).allSatisfy { $0.device != "too-future" })

        remote.saw([.init(device: "bad", at: start + 60, identifier: series)])
        #expect(remote.exactPlays(now: start + 70).allSatisfy { $0.device != "bad" })
    }

    @Test("remote playback carries its clock and distinguishes movement from a pause")
    func remotePlaybackClock() throws {
        let start = Date(timeIntervalSince1970: 2_000)
        let movie = MediaIdentifier(550, .movie)
        var remote = RemotePlays()
        remote.saw([.init(
            device: "tv", at: start, identifier: movie, fraction: 0.25, seconds: 900
        )])

        var play = try #require(remote.plays["tv"])
        #expect(play.moving)
        #expect(play.fraction == 0.25)
        #expect(play.estimatedSeconds(now: start + 4) == 904)

        remote.saw([.init(
            device: "tv", at: start + 15, identifier: movie, fraction: 0.25, seconds: 900
        )])
        play = try #require(remote.plays["tv"])
        #expect(!play.moving)
        #expect(play.estimatedSeconds(now: start + 20) == 900)
        #expect(play.isActive(now: start + 15 + RemotePlays.liveRetention))
        #expect(!play.isActive(now: start + 15 + RemotePlays.liveRetention + 1))

        remote.saw([.init(
            device: "tv", at: start + 30, identifier: movie, fraction: 0.26, seconds: 915
        )])
        play = try #require(remote.plays["tv"])
        #expect(play.moving)
        #expect(play.estimatedSeconds(now: start + 34) == 919)

        // Starting at the saved second and pausing at it are indistinguishable from position alone. New producers
        // carry the state explicitly; it must override the legacy equality inference in both directions.
        remote.saw([.init(
            device: "tv", at: start + 40, identifier: movie, fraction: 0.26, seconds: 915, playing: true
        )])
        play = try #require(remote.plays["tv"])
        #expect(play.moving)
        remote.saw([.init(
            device: "tv", at: start + 45, identifier: movie, fraction: 0.27, seconds: 920, playing: false
        )])
        play = try #require(remote.plays["tv"])
        #expect(!play.moving)
    }

    @Test("assistant queues and connection identities match their capability")
    func assistantValueContracts() {
        #expect(AssistantAction.watchlistAdd(title).queue == .library)
        #expect(AssistantAction.watchlistRemove(title).queue == .library)
        #expect(AssistantAction.seen(title, value: true, season: nil, episode: nil).queue == .library)
        #expect(AssistantAction.rate(title, .love).queue == .library)
        #expect(AssistantAction.play(title, season: nil, episode: nil).queue == .tv)
        #expect(AssistantAction.playTrailer(title).queue == .tv)

        let grant = AssistantGrant(grant: "g1", client: "Siri", ops: ["play"], cap: 2,
                                   createdAt: 1, expiresAt: 2, revokedAt: 3, state: .revoked)
        let read = AssistantRead(grant: "g2", client: "Widget", createdAt: 4,
                                 expiresAt: 5, revokedAt: 6, state: .expired)
        let connections = AssistantConnections(grants: [grant], reads: [read], plays: [read])
        #expect(grant.id == "g1" && read.id == "g2")
        #expect(connections.grants == [grant] && connections.reads == [read] && connections.plays == [read])
    }
}

private final class MinimalBackend: PlayerBackend, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    var state = PlaybackState.idle
    var audioTracks: [MediaTrack] = []
    var subtitleTracks: [MediaTrack] = []

    func progress() -> AsyncStream<PlaybackProgress> { AsyncStream { $0.finish() } }
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool { true }
    func play() {}
    func pause() {}
    func stop() {}
    func seek(to time: TimeInterval) async {}
    func selectTrack(_ track: MediaTrack) {}
}
