import Foundation
import Testing
@testable import DenKit

/// The measured-rate picks (what the origin delivers decides the release), made once in the shared session for tvOS and iOS. The fixture is an
/// episode evening: every release ready, 587–10 864 MiB, a 58-minute episode, and the origin
/// serving most of them at 8–11 Mbps.
@Suite("Playback session: measured-rate picks")
struct PlaybackSessionRateTests {
    private static let mib = 1_048_576
    private static let runtime: TimeInterval = 58 * 60

    /// Rank order (quality first): two 2160p DV, a 2160p AMZN, a 1080p that fits ~9 Mbps, a tiny 720p.
    private static func dexter(stored: Double? = nil) -> PlaybackSession {
        let sizes = [10_459, 10_864, 6_502, 2_900, 587]
        return PlaybackSession(candidates: sizes.map { .init(isReady: true, sizeBytes: $0 * mib) },
                               runtime: runtime, storedRates: .init(ready: stored))
    }

    @Test("this session's measurement replaces a stale stored rate, and the next move is the best that fits")
    func measuredRateWins() {
        // 115.8 Mbps from earlier, fast plays: the stored ceiling would carry the 10.8 GB file.
        var session = Self.dexter(stored: 115.8)
        #expect(session.nextReady() == 1, "a stale fast estimate fits everything, so the next ranked release")

        session.opened(originBytes: 0, at: 100)
        #expect(session.originDelivered(bytes: 10_000_000, at: 110, duration: nil) == nil,
                "judged only after the startup window")
        // 22.5 MB in 20 s is 9 Mbps against the ~25 Mbps the 10.2 GiB release needs.
        let measured = session.originDelivered(bytes: 22_500_000, at: 120, duration: Self.runtime)
        #expect(measured == 9)
        #expect(session.planningMbps == 9, "tonight's measurement wins over last week's")
        #expect(session.originDelivered(bytes: 90_000_000, at: 200, duration: Self.runtime) == nil,
                "one judgement per load")

        #expect(session.nextReady() == 3, "the 2.9 GB 1080p, not the 10.8 GB file and not the 587 MiB one")
        #expect(session.lighterAlternative() == 3)
    }

    @Test("a link that keeps up proves nothing and changes no pick")
    func keepingUpIsNotEvidence() {
        var session = Self.dexter()
        session.opened(originBytes: 0, at: 0)
        // 80 MB in 20 s is 32 Mbps, above the release's own ~25: a full window parks, so this is no ceiling.
        #expect(session.originDelivered(bytes: 80_000_000, at: 20, duration: Self.runtime) == nil)
        #expect(session.planningMbps == nil)
        #expect(session.nextReady() == 1)
    }

    @Test("a rate is a preference, never a filter: with nothing that fits, the ladder keeps its order")
    func nothingFits() {
        let session = PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 9_000 * Self.mib),
                                                   .init(isReady: true, sizeBytes: 8_000 * Self.mib)],
                                      runtime: Self.runtime, storedRates: .init(ready: 2))
        #expect(session.nextReady() == 1)
    }

    @Test("an automatic move never lands on a release the debrid must fetch, even one that fits")
    func fittingMustBeReady() {
        let session = PlaybackSession(candidates: [.init(isReady: true, sizeBytes: 9_000 * Self.mib),
                                                   .init(isReady: false, sizeBytes: 900 * Self.mib),
                                                   .init(isReady: true, sizeBytes: 2_000 * Self.mib)],
                                      runtime: Self.runtime, storedRates: .init(ready: 9))
        #expect(session.nextReady() == 2)
    }

    @Test("without a runtime nothing is sized, so nothing changes")
    func noRuntime() {
        var session = Self.dexter(stored: 9)
        session.runtime = nil
        #expect(session.nextReady() == 1)
        #expect(session.lighterAlternative() == 2, "the first ready release a real step (≤85%) lighter")
    }

    @Test("the stuck prompt offers the best release that fits, not the smallest")
    func suggestionFollowsTheFitRule() {
        var measured = Self.dexter()
        measured.opened(originBytes: 0, at: 0)
        _ = measured.originDelivered(bytes: 22_500_000, at: 20, duration: Self.runtime)
        #expect(measured.suggestedAlternative() == 3, "the 2.9 GB 1080p plays through at 9 Mbps")

        // No rate known: only which download lands first matters, so the smallest real step down.
        #expect(Self.dexter().suggestedAlternative() == 4)
    }

    @Test("a release still to be fetched is judged by what fetches deliver")
    func uncachedSuggestionUsesTheUncachedRate() {
        let session = PlaybackSession(candidates: [.init(isReady: false, sizeBytes: 7_000 * Self.mib),
                                                   .init(isReady: false, sizeBytes: 3_500 * Self.mib),
                                                   .init(isReady: false, sizeBytes: 1_200 * Self.mib)],
                                      runtime: Self.runtime, storedRates: .init(ready: 100, prepared: 4))
        #expect(session.suggestedAlternative() == 2, "4 Mbps carries ~1.5 GB over 58 min: the 3.5 GB one doesn't fit")
    }

    @Test("a measurement on a release being fetched does not cap the cached ones")
    func uncachedMeasurementStaysInItsPipe() {
        var session = PlaybackSession(candidates: [.init(isReady: false, sizeBytes: 7_000 * Self.mib),
                                                   .init(isReady: true, sizeBytes: 6_000 * Self.mib)],
                                      runtime: Self.runtime)
        session.opened(originBytes: 0, at: 0)
        #expect(session.originDelivered(bytes: 5_000_000, at: 20, duration: Self.runtime) == 2)
        #expect(session.planningPreparedMbps == 2)
        #expect(session.planningMbps == nil)
    }

    @Test("a new load starts a new measurement")
    func moveResetsTheWindow() {
        var session = Self.dexter()
        session.opened(originBytes: 0, at: 0)
        session.move(to: 1)
        #expect(session.originDelivered(bytes: 22_500_000, at: 20, duration: Self.runtime) == nil,
                "the window belonged to the release that was left")
    }

    @Test("mid-playback live rate suggests the best ready fitting release, preferring ready over unready")
    func liveRatePrefersReadyFittingRelease() {
        let session = PlaybackSession(
            candidates: [
                .init(isReady: true, sizeBytes: 12_000 * Self.mib),
                .init(isReady: false, sizeBytes: 2_500 * Self.mib),
                .init(isReady: true, sizeBytes: 2_800 * Self.mib),
                .init(isReady: true, sizeBytes: 600 * Self.mib),
            ],
            runtime: Self.runtime
        )
        #expect(session.suggestedAlternative(liveMbps: 9) == 2,
                "picks the ready 2.8 GB release that fits 9 Mbps over the unready 2.5 GB and tiny 600 MiB ones")
    }

    @Test("RankedStream maps carry SourcePresentation and SourceControl by URL")
    func rankedStreamPresentationAndControlMaps() {
        let url = URL(string: "https://example.com/movie.mkv")!
        let presentation = SourcePresentation(name: "4K REMUX", description: "Dolby Vision · Atmos")
        let control = SourceControl(sourceOptionID: "opt-1", readiness: .ready, actions: [.play],
                                    availabilityTier: .instant)
        let hints = BehaviorHints(bingeGroup: nil, notWebReady: false, proxyHeaders: nil,
                                  countryAllowlist: nil, videoHash: nil, videoSize: nil)
        let stream = AddonStream(id: "s1", url: url, title: "Movie", behaviorHints: hints,
                                 presentation: presentation, sourceControl: control)
        let ranked = [RankedStream(stream: stream, metadata: StreamMetadata())]
        #expect(ranked.streamPresentationMap[url] == presentation)
        #expect(ranked.streamControlMap[url] == control)
    }
}
