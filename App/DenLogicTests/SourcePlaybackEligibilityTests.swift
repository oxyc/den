import DenKit
import Foundation
import Testing
@testable import Den

@Suite("Sources playback eligibility")
struct SourcePlaybackEligibilityTests {
    private func ranked(_ name: String, _ control: SourceControl?) -> RankedStream {
        let stream = AddonStream(
            id: name, url: URL(string: "https://media.example/\(name)")!, title: name,
            behaviorHints: .none, sourceControl: control
        )
        return RankedStream(stream: stream, metadata: StreamMetadata())
    }

    @Test("a failed ready source never falls through to preparing, unavailable, or unknown URLs")
    func nonPlayFallbacksAreExcluded() {
        let selected = ranked("ready", SourceControl(
            sourceOptionID: "ready", readiness: .ready, actions: [.play]))
        let preparing = ranked("preparing", SourceControl(
            sourceOptionID: "preparing", readiness: .preparing, actions: []))
        let unavailable = ranked("unavailable", SourceControl(
            sourceOptionID: "unavailable", readiness: .unavailable, actions: [.prepare]))
        let unknown = ranked("unknown", SourceControl(
            sourceOptionID: "unknown", readiness: .unknown, actions: []))

        #expect(SourcePlaybackEligibility.candidates(
            in: [selected, preparing, unavailable, unknown], selected: selected
        ) == [selected.stream.url])
    }

    @Test("a non-play selection cannot use a later playable row")
    func nonPlaySelectionIsIneligible() {
        let selected = ranked("prepare", SourceControl(
            sourceOptionID: "prepare", readiness: .unavailable, actions: [.prepare]))
        let later = ranked("ready", SourceControl(
            sourceOptionID: "ready", readiness: .ready, actions: [.play]))

        #expect(SourcePlaybackEligibility.candidates(in: [selected, later], selected: selected).isEmpty)
    }

    @Test("automatic playback excludes contract rows without a play action and keeps legacy HTTP rows")
    func automaticPlaybackUsesOnlyEligibleRows() {
        let prepare = ranked("prepare", SourceControl(
            sourceOptionID: "prepare", readiness: .unavailable, actions: [.prepare]))
        let legacy = ranked("legacy", nil)
        let ready = ranked("ready", SourceControl(
            sourceOptionID: "ready", readiness: .ready, actions: [.play]))

        #expect(SourcePlaybackEligibility.playableSources(in: [prepare, legacy, ready]) == [legacy, ready])
    }
}
