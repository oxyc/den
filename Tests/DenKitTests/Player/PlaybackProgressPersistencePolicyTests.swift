import Foundation
import Testing
@testable import DenKit

@Suite("Playback progress persistence policy")
struct PlaybackProgressPersistencePolicyTests {
    private typealias Policy = PlaybackProgressPersistencePolicy

    @Test("source duration wins; expected runtime only replaces an unusable source duration")
    func durationFallback() {
        #expect(Policy.duration(source: 3_600, expected: 2_400) == 3_600)
        #expect(Policy.duration(source: 0, expected: 2_400) == 2_400)
        #expect(Policy.duration(source: .nan, expected: 2_400) == 2_400)
        #expect(Policy.duration(source: .infinity, expected: 2_400) == 2_400)
        #expect(Policy.duration(source: 0, expected: nil) == 0)
        #expect(Policy.duration(source: 0, expected: 0) == 0)
        #expect(Policy.duration(source: 0, expected: -.infinity) == 0)
    }

    @Test("episode and movie floors reject accidental starts")
    func contentFloors() {
        let played = Policy.Evidence(sourceEverPlayed: true)
        #expect(Policy.fraction(duration: 2_820, time: 8, content: .episode, evidence: played) == nil)
        #expect(Policy.fraction(duration: 2_820, time: 9, content: .episode, evidence: played) != nil)
        #expect(Policy.fraction(duration: 2_820, time: 30, content: .movie, evidence: played) == nil)
        #expect(Policy.fraction(duration: 2_820, time: 31, content: .movie, evidence: played) != nil)
        #expect(Policy.fraction(duration: 100, time: 3, content: .movie, evidence: played) == 0.03)
    }

    @Test("read-ahead without playback evidence never persists")
    func evidenceRequired() {
        #expect(Policy.fraction(duration: 3_000, time: 1_500, content: .episode, evidence: .init()) == nil)
        #expect(Policy.fraction(
            duration: 3_000, time: 1_500, content: .episode,
            evidence: .init(everRenderedAFrame: true)
        ) == 0.5)
    }

    @Test("completion evidence and watched threshold normalize to one")
    func completionNormalization() {
        let played = Policy.Evidence(sourceEverPlayed: true)
        #expect(Policy.fraction(duration: 100, time: 94, content: .movie, evidence: played) == 0.94)
        #expect(Policy.fraction(duration: 100, time: 95, content: .movie, evidence: played) == 1)
        #expect(Policy.fraction(
            duration: 100, time: 91, content: .movie,
            evidence: .init(naturallyFinished: true)
        ) == 1)
        #expect(Policy.fraction(
            duration: 0, time: 0, content: .movie,
            evidence: .init(naturallyFinished: true)
        ) == 1, "an authoritative EOF remains completion when the source never reports duration")
        #expect(Policy.fraction(
            duration: 100, time: 91, content: .movie,
            evidence: .init(creditsReached: true, sourceEverPlayed: true)
        ) == 1)
    }

    @Test("first eligible save is immediate, then cadence is thirty seconds")
    func cadence() {
        var cadence = Policy.Cadence()
        let start = ContinuousClock.now
        #expect(cadence.due(at: start) && !cadence.hasSaved)
        cadence.saved(at: start)
        #expect(cadence.hasSaved)
        #expect(!cadence.due(at: start.advanced(by: .seconds(29))))
        #expect(cadence.due(at: start.advanced(by: .seconds(30))))
    }

    @Test("a playing position always goes out; a periodic save while paused stays local")
    func delivery() {
        // Another device counts a play live after its last write; every 30 s save must reach it.
        #expect(Policy.saveInterval < .seconds(RemotePlays.liveRetention))
        #expect(Policy.delivers(periodic: true, playing: true))
        #expect(!Policy.delivers(periodic: true, playing: false))
        #expect(Policy.delivers(periodic: false, playing: false), "a pause or an exit")
        #expect(Policy.delivers(periodic: false, playing: true), "a resume")
    }

    @Test("one lost periodic delivery is replaced before live playback expires")
    func oneLostDelivery() {
        let written = Date(timeIntervalSince1970: 1_000)
        let replacementWritten = written.addingTimeInterval(60)
        let replacementObserved = written.addingTimeInterval(70)
        let title = MediaIdentifier(7, .movie)
        var remote = RemotePlays()

        // The first eligible save is delivered immediately. The 30 s save is lost; the next 30 s save waits for
        // the five-second debounce and a consumer can take another five seconds to observe it.
        remote.saw([.init(device: "tv", at: written, identifier: title,
                          fraction: 0.1, seconds: 300, playing: true)])
        #expect(remote.exactPlays(now: replacementObserved).count == 1,
                "the old observation stays visible until the replacement can be pulled")
        remote.saw([.init(device: "tv", at: replacementWritten, identifier: title,
                          fraction: 0.12, seconds: 360, playing: true)])
        #expect(remote.exactPlays(now: replacementObserved).first?.seconds == 360)
        #expect(remote.exactPlays(now: replacementWritten.addingTimeInterval(
            RemotePlays.liveRetention
        )).count == 1)
        #expect(remote.exactPlays(now: replacementWritten.addingTimeInterval(
            RemotePlays.liveRetention + 1
        )).isEmpty, "an abandoned play still retires at the bounded deadline")
    }
}
