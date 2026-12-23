import Foundation
import Testing
@testable import DenKit

/// The quieter judgements around playback: where a source starts, what it has earned, and whether the
/// "isn't starting" prompt has any business appearing. Each term below was added after that prompt showed
/// over something that was fine, or after a good release was remembered as dead.
@Suite("ResumePolicy — where a source starts and what it earns")
struct ResumePolicyTests {
    // MARK: - Resume clamping

    /// Stored positions and reported durations come from different places. One resume point reached 2535s
    /// for a 2530s release, and seeking past the last frame wedges the engine into a spinner.
    @Test("a resume point past the end restarts from the beginning")
    func test_clampsPastEnd() {
        #expect(ResumePolicy.clampedResume(2535, duration: 2530) == 0)
        // The guard band counts too — landing 2s from the end is the same trap.
        #expect(ResumePolicy.clampedResume(2528, duration: 2530) == 0)
        #expect(ResumePolicy.clampedResume(1200, duration: 2530) == 1200)
    }

    /// A duration of 0 means the source hasn't reported one yet — not evidence the position is wrong.
    @Test("an unknown duration leaves the request alone")
    func test_unknownDurationDoesNotClamp() {
        #expect(ResumePolicy.clampedResume(1200, duration: 0) == 1200)
        #expect(ResumePolicy.clampedResume(nil, duration: 2530) == nil)
        #expect(ResumePolicy.clampedResume(0, duration: 2530) == 0)
    }

    // MARK: - What a source has earned

    /// The memory lasts a fortnight, so a wrong entry costs a good release for two weeks.
    @Test("only a source that drew nothing AND went nowhere is remembered unplayable")
    func test_neverPlayed() {
        #expect(ResumePolicy.neverPlayed(everRenderedAFrame: false, playhead: 5, startedAt: 0))
        // Drew a frame → it plays, whatever else happened.
        #expect(ResumePolicy.neverPlayed(everRenderedAFrame: true, playhead: 5, startedAt: 0) == false)
        // Abandoned partway through a watch is a different thing entirely.
        #expect(ResumePolicy.neverPlayed(everRenderedAFrame: false, playhead: 900, startedAt: 0) == false)
        // Measured from where THIS load began, so a resume that moves a little has still gone nowhere.
        #expect(ResumePolicy.neverPlayed(everRenderedAFrame: false, playhead: 1205, startedAt: 1200))
    }

    @Test("a source counts as started only once it is past the threshold")
    func test_hasStarted() {
        #expect(ResumePolicy.hasStarted(playhead: 30, startedAt: 0, threshold: 30))
        #expect(ResumePolicy.hasStarted(playhead: 29, startedAt: 0, threshold: 30) == false)
        // Relative to this load's own start, not to zero.
        #expect(ResumePolicy.hasStarted(playhead: 1235, startedAt: 1200, threshold: 30))
    }

    // MARK: - The stuck prompt

    private let limits = ResumePolicy.StuckPromptLimits(afterLoad: 25, afterPlayheadMoved: 12)
    private func state(dismissed: Bool = false, started: Bool = false, paused: Bool = false,
                       sinceLoad: TimeInterval = 60,
                       sinceMoved: TimeInterval = 30) -> ResumePolicy.StuckPromptState {
        .init(dismissed: dismissed, sourceEverPlayed: started, isPaused: paused,
              sinceLoad: sinceLoad, sincePlayheadMoved: sinceMoved)
    }

    @Test("a source that never got going, long enough, offers the prompt")
    func test_promptShows() {
        #expect(ResumePolicy.shouldOfferStuckPrompt(state(), limits: limits))
    }

    /// The three ways it must stay hidden, each a bug that shipped.
    @Test("a started, paused or dismissed source never sees it")
    func test_promptSuppressed() {
        // A pause twenty minutes in is not a failed start.
        #expect(ResumePolicy.shouldOfferStuckPrompt(state(paused: true), limits: limits) == false)
        // A source that already played cannot be "not starting".
        #expect(ResumePolicy.shouldOfferStuckPrompt(state(started: true), limits: limits) == false)
        // "Keep waiting" means keep waiting.
        #expect(ResumePolicy.shouldOfferStuckPrompt(state(dismissed: true), limits: limits) == false)
    }

    /// A 5.5 GB 4K release took ~15s to produce its first frame; interrupting that is worse than waiting.
    @Test("a slow but healthy open is left alone")
    func test_promptWaitsForABigFile() {
        #expect(ResumePolicy.shouldOfferStuckPrompt(state(sinceLoad: 20), limits: limits) == false)
        #expect(ResumePolicy.shouldOfferStuckPrompt(state(sinceMoved: 5), limits: limits) == false,
                "a picture that moved recently is not stuck")
        // Both thresholds must be past, not either.
        #expect(ResumePolicy.shouldOfferStuckPrompt(state(sinceLoad: 26, sinceMoved: 13), limits: limits))
    }

    /// Movement, in either direction. The observed failure: switching source mid-episode, where the new
    /// source opens EARLIER than the outgoing one's position — which the position tracker still holds,
    /// because it resets per load and the progress reading does not. Forward-only meant the new source had
    /// to climb back to the old high-water mark before any of its motion counted, so a stream playing
    /// perfectly well banked "frozen" seconds and was offered as stuck.
    @Test("a playhead that moves at all is alive, backwards included")
    func test_playheadMoved() {
        #expect(ResumePolicy.playheadMoved(12, from: 11), "ordinary forward playback")
        #expect(!ResumePolicy.playheadMoved(11.2, from: 11), "a twitch below the floor is not movement")
        #expect(!ResumePolicy.playheadMoved(11, from: 11), "and standing still certainly isn't")

        // The bug, in one line: a new source at 34s while the tracker still holds the old one's 740s.
        #expect(ResumePolicy.playheadMoved(34, from: 740))
        #expect(ResumePolicy.playheadMoved(4, from: 740), "and from its very first seconds")

        // A scrub backwards is movement too — that was already true of the pump's own tracker.
        #expect(ResumePolicy.playheadMoved(600, from: 740))
        // But jitter in a reading must not read as a seek, so backwards has a wider floor than forwards.
        #expect(!ResumePolicy.playheadMoved(739.5, from: 740))

        // A fresh load parks the tracker at -1 so the first reading always registers, wherever it lands.
        #expect(ResumePolicy.playheadMoved(0, from: -1))
        #expect(ResumePolicy.playheadMoved(740, from: -1))
    }
}
