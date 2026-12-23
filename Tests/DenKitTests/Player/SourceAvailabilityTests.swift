import Foundation
import Testing
@testable import DenKit

/// The availability decisions both native players read (`SourceAvailability`, `PlaybackSession`), against source
/// lists shaped like Hearth's stream answers: play tickets (`/p/<ticket>`) carrying `denSource` and no neutral
/// playback locators, which is what a TV's automatic Play hands the player.
@Suite("Source availability")
struct SourceAvailabilityTests {
    private let base = URL(string: "https://hearth.example/config")!

    /// Decode a Hearth stream answer the way the apps do, and rank it without reordering.
    private func ranked(_ body: String) async throws -> [RankedStream] {
        let http = MockHTTPClient().on("/stream/movie/", .json(body))
        let client = AddonClient(httpClient: http, baseURL: base,
                                 hearthManifestURL: base.appendingPathComponent("manifest.json"),
                                 sourcePresentationLocale: "en-US")
        return try await client.streams(type: .movie, id: "tt1").map {
            RankedStream(stream: $0, metadata: StreamMetadata())
        }
    }

    /// A Hearth stream answer; a nil readiness is a stream that carries no `denSource` at all.
    private static func answer(_ sources: [(readiness: String?, actions: String)]) -> String {
        let streams = sources.enumerated().map { index, source in
            let control = source.readiness.map {
                #","denSource":{"contentRef":"video-opaque","sourceOptionId":"src_\#(index)","#
                    + #""readiness":"\#($0)","actions":[\#(source.actions)]}"#
            } ?? ""
            return #"{"name":"1080p","description":"Not ready yet","url":"https://hearth.example/p/ticket\#(index)""#
                + control + "}"
        }
        return #"{"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"en-US"},"#
            + #""streams":[\#(streams.joined(separator: ","))]}"#
    }

    /// The player's session for a list, built as `PlayerModel` builds it from the route's readiness map.
    private static func session(_ streams: [RankedStream]) -> PlaybackSession {
        let readiness = streams.hearthPlaybackReadinessMap
        return PlaybackSession(candidates: streams.map {
            .init(readiness: SourceAvailability.Readiness(listed: readiness[$0.stream.url]))
        })
    }

    @Test("play tickets that aren't cached are never counted ready (the evening of six '6 ready' dead sources)")
    func uncachedTicketsAreNotReady() async throws {
        let streams = try await ranked(Self.answer([
            (nil, ""), (nil, ""), (nil, ""), (nil, ""), ("unavailable", #""prepare""#), ("preparing", ""),
        ]))
        #expect(streams.count == 6)
        #expect(streams.allSatisfy { $0.hearthPlaybackSource == nil }, "tickets carry no neutral locators")
        #expect(streams.hearthPlaybackReadinessMap.count == 6, "every ticket's readiness reaches the player")
        let session = Self.session(streams)
        #expect(session.describeCandidates
                == "6 candidate source(s) — 0 ready, 4 readiness unknown, 2 need preparing, sizes unknown")
        #expect(SourceAvailability.playButton(controls: streams.map(\.stream.sourceControl)) == .play,
                "a source that reported nothing may still play directly")
    }

    @Test("a stream with no denSource is unknown, never ready")
    func absentReadinessIsUnknown() {
        #expect(SourceAvailability.Readiness(nil) == .unknown)
        #expect(SourceAvailability.Readiness(listed: nil) == .unknown)
        #expect(SourceAvailability.Readiness(listed: .unknown) == .unknown)
        #expect(SourceAvailability.Readiness(readiness: .ready, actions: []) == .unknown,
                "ready without a play action is not something Den can play")
        #expect(SourceAvailability.Readiness(readiness: .ready, actions: [.play]) == .ready)
        #expect(SourceAvailability.Readiness(readiness: .preparing, actions: []) == .preparable)
        #expect(SourceAvailability.Readiness(readiness: .unavailable, actions: [.prepare]) == .preparable)
        #expect(SourceAvailability.Readiness(readiness: .unavailable, actions: []) == .undeliverable)
    }

    @Test("the Play button: any ready plays; else any preparable needs preparing; else not available")
    func playButtonStates() async throws {
        let mixed = try await ranked(Self.answer([("unavailable", #""prepare""#), ("ready", #""play""#)]))
        #expect(SourceAvailability.playButton(controls: mixed.map(\.stream.sourceControl)) == .play)

        let uncached = try await ranked(Self.answer([("unavailable", #""prepare""#), ("preparing", "")]))
        #expect(SourceAvailability.playButton(controls: uncached.map(\.stream.sourceControl)) == .needsPreparing)

        let dead = try await ranked(Self.answer([("unavailable", ""), ("unavailable", "")]))
        #expect(SourceAvailability.playButton(controls: dead.map(\.stream.sourceControl)) == .notAvailable)

        #expect(SourceAvailability.playButton(controls: [nil]) == .play, "a stock Stremio stream plays directly")
    }

    @Test("a dead ticket moves to the next source at once, and the last one ends as the title unavailable")
    func deadTicketAdvances() {
        var session = PlaybackSession(candidates: [.init(readiness: .unknown), .init(readiness: .undeliverable),
                                                   .init(readiness: .ready)])
        #expect(session.ticketAnswered(.dead, waited: 3) == .decide(.init(.next(2), condemnsCurrent: true)),
                "no wait, and the undeliverable source in between is never tried")
        session.move(to: 2)
        let last = session.ticketAnswered(.dead, waited: 3)
        #expect(last == .decide(.init(.end(.unavailable), condemnsCurrent: true)))
        #expect(PlaybackSession.EndReason.unavailable.isTitleUnavailable)
    }

    @Test("a dead source that was being prepared moves on to the next that needs preparing")
    func deadPreparableMovesToNextPreparable() {
        let session = PlaybackSession(candidates: [.init(readiness: .preparable), .init(readiness: .undeliverable),
                                                   .init(readiness: .preparable)])
        #expect(session.ticketDead() == .init(.next(2), condemnsCurrent: true))
        let ready = PlaybackSession(candidates: [.init(readiness: .ready), .init(readiness: .preparable)])
        #expect(ready.ticketDead() == .init(.end(.unavailable), condemnsCurrent: true),
                "a ready source's death does not start a download nobody asked for")
    }

    @Test("preparing with no progress says so, and offers actions after 10 s")
    func preparingWithoutProgress() {
        let session = PlaybackSession(candidates: [.init(readiness: .preparable), .init(readiness: .ready)])
        let early = session.ticketAnswered(.preparing(progress: 0, retryAfter: nil), waited: 4)
        #expect(early == .wait(.seconds(PlayTicket.pollInterval), .init(progress: nil, waited: 4)))
        guard case .wait(_, let status) = early else { return }
        #expect(status.percent == nil, "a reported 0 is no progress, never \"0%\"")
        #expect(!status.offersActions)

        guard case .wait(let delay, let late) = session.ticketAnswered(.preparing(progress: nil, retryAfter: 5),
                                                                       waited: 10) else {
            Issue.record("a preparable source keeps waiting at 10 s")
            return
        }
        #expect(delay == .seconds(5), "the Retry-After the answer named")
        #expect(late.offersActions, "Try another source and Cancel appear after 10 s with no progress")

        let moving = SourceAvailability.Preparing(progress: 0.35, waited: 60)
        #expect(moving.percent == 35)
        #expect(!moving.offersActions, "a preparation that is moving needs no way out")
    }

    @Test("only a source that needs preparing waits past the start deadline")
    func preparingDeadlineByReadiness() {
        let unknown = PlaybackSession(candidates: [.init(readiness: .unknown), .init(readiness: .ready)])
        #expect(unknown.ticketAnswered(.preparing(progress: nil, retryAfter: nil), waited: unknown.startDeadline)
                == .decide(.init(.next(1))), "a source taken for an instant start gets its start deadline")
        let preparable = PlaybackSession(candidates: [.init(readiness: .preparable), .init(readiness: .ready)])
        if case .decide = preparable.ticketAnswered(.preparing(progress: nil, retryAfter: nil),
                                                    waited: preparable.startDeadline) {
            Issue.record("a source being prepared keeps waiting past the start deadline")
        }
    }

    @Test("try another source: ready, then unreported, then preparable; never undeliverable; else the end state")
    func tryAnotherOrder() {
        var session = PlaybackSession(candidates: [
            .init(readiness: .preparable), .init(readiness: .undeliverable), .init(readiness: .preparable),
            .init(readiness: .unknown), .init(readiness: .ready),
        ])
        #expect(session.tryAnother() == .init(.next(4)))
        session.move(to: 4)
        #expect(session.tryAnother() == .init(.end(.unavailable)), "nothing after the last source")
        var back = PlaybackSession(candidates: [.init(readiness: .preparable), .init(readiness: .undeliverable),
                                                .init(readiness: .preparable)])
        #expect(back.tryAnother() == .init(.next(2)))
        back.move(to: 2)
        #expect(back.tryAnother() == .init(.end(.unavailable)))
        #expect(!back.tryAnother().condemnsCurrent, "the source left behind may still finish preparing")
    }

    @Test("auto-pick never chooses a non-ready source while a ready one exists")
    func rankingGuard() {
        #expect(DeliveryRate.autoPickIndex(sizes: [nil, nil, nil], ready: [false, false, true],
                                           runtime: nil, ceilingMbps: nil) == 2,
                "without any rate, the ready release still beats the higher-ranked ones")
        let gib = 1_073_741_824
        #expect(DeliveryRate.autoPickIndex(sizes: [2 * gib, 20 * gib, 4 * gib], ready: [false, true, true],
                                           runtime: 7_200, ceilingMbps: 10) == 2,
                "the best ready release that fits the rate")
        #expect(DeliveryRate.autoPickIndex(sizes: [2 * gib, 20 * gib], ready: [false, true],
                                           runtime: 7_200, ceilingMbps: 10) == 1,
                "a ready release that doesn't fit still beats a non-ready one")
        #expect(DeliveryRate.autoPickIndex(sizes: [nil, nil], ready: [false, false],
                                           runtime: nil, ceilingMbps: nil) == nil, "nothing ready: rank order")

        let session = PlaybackSession(candidates: [.init(readiness: .preparable), .init(readiness: .unknown),
                                                   .init(readiness: .ready)])
        #expect(session.firstPick() == 2)
        #expect(session.nextReady() == 2, "an automatic move lands on ready before unreported")
        var chosen = session
        chosen.viewerChosen.insert(0)
        #expect(chosen.firstPick() == 0, "a source the viewer chose themselves is kept")
    }
}
