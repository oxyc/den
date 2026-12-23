import ActivityKit
import CoreSpotlight
@testable import Den
import DenKit
import DenLibraryClient
import XCTest

final class MobileSystemIntegrationTests: XCTestCase {
    /// `PairedLibrarySessionTests` proves a TV's synced position publishes a controllable receipt; this is what the
    /// coordinator then does with that receipt (the ID shape is `MobileRemoteActivityCoordinator.playbackID`).
    private let tvMovie = "0000000000000003:movie:550:-:-"

    func testControllableTVReceiptRequestsAnActivity() {
        XCTAssertEqual(plan(playbackID: tvMovie), .request(playbackID: tvMovie))
    }

    func testLiveActivityForTheSamePlaybackIsUpdated() {
        XCTAssertEqual(plan(playbackID: tvMovie, current: .init(playbackID: tvMovie, state: .active)), .update)
        XCTAssertEqual(plan(playbackID: tvMovie, current: .init(playbackID: tvMovie, state: .stale)), .update)
    }

    func testEndedActivityForTheSamePlaybackIsReplaced() {
        XCTAssertEqual(plan(playbackID: tvMovie, current: .init(playbackID: tvMovie, state: .ended)),
                       .request(playbackID: tvMovie),
                       "ActivityKit ignores updates to an ended activity, so it would never show again")
    }

    func testDismissedActivityStaysAwayUntilPlaybackChanges() {
        XCTAssertEqual(plan(playbackID: tvMovie, current: .init(playbackID: tvMovie, state: .dismissed)),
                       .skip(.dismissed))
        let episode = "0000000000000003:tv:1396:2:3"
        XCTAssertEqual(plan(playbackID: episode, current: .init(playbackID: tvMovie, state: .dismissed)),
                       .request(playbackID: episode))
    }

    func testEveryEarlyExitNamesItsReason() {
        XCTAssertEqual(plan(activitiesEnabled: false, playbackID: tvMovie), .skip(.activitiesDisabled))
        XCTAssertEqual(plan(hasSession: false, playbackID: tvMovie), .skip(.noSession))
        XCTAssertEqual(plan(playbackID: nil), .skip(.noReceipt))
        XCTAssertEqual(plan(playbackID: tvMovie, controllable: false), .skip(.staleReceipt))
    }

    private func plan(activitiesEnabled: Bool = true, hasSession: Bool = true, playbackID: String?,
                      controllable: Bool = true,
                      current: MobileRemoteActivityPlan.Current? = nil) -> MobileRemoteActivityPlan {
        MobileRemoteActivityPlan.decide(
            activitiesEnabled: activitiesEnabled, hasSession: hasSession, playbackID: playbackID,
            controllable: controllable, current: current
        )
    }

    func testRemoteActivityAdvancesOnlyWhilePlaying() {
        let observed = Date(timeIntervalSince1970: 1_000)
        let paused = DenRemotePlaybackAttributes.ContentState(
            title: "Example", episode: "S2 · E3", targetName: "Living Room",
            fraction: 0.25, elapsedSeconds: 900, durationSeconds: 3_600,
            isPlaying: false, observedAt: observed
        )
        XCTAssertEqual(paused.estimatedElapsedSeconds, 900)
        XCTAssertEqual(paused.estimatedRemainingSeconds, 2_700)
        XCTAssertEqual(paused.displayProgress, 0.25)
        XCTAssertEqual(paused.playbackInterval?.lowerBound, observed.addingTimeInterval(-900))
        XCTAssertEqual(paused.playbackInterval?.upperBound, observed.addingTimeInterval(2_700))
    }

    func testRemoteActivityClampsProgress() {
        let state = DenRemotePlaybackAttributes.ContentState(
            title: "Example", episode: nil, targetName: "TV", fraction: 1.4,
            elapsedSeconds: nil, durationSeconds: nil, isPlaying: false, observedAt: .now
        )
        XCTAssertEqual(state.displayProgress, 1)
        XCTAssertNil(state.estimatedRemainingSeconds)
    }

    private func card(playing: Bool, elapsed: Double? = 900, duration: Double? = 3_600,
                      observed: Date) -> DenRemotePlaybackAttributes.ContentState {
        .init(title: "Example", episode: nil, targetName: "TV", fraction: 0.25, elapsedSeconds: elapsed,
              durationSeconds: duration, isPlaying: playing, observedAt: observed)
    }

    func testPlayingCardClockAdvancesFromTheObservationWithoutUpdates() {
        let observed = Date(timeIntervalSince1970: 1_000)
        let playing = card(playing: true, observed: observed)
        XCTAssertEqual(playing.playbackInterval, observed.addingTimeInterval(-900)...observed.addingTimeInterval(2_700),
                       "the card's timer views run off this interval, so it must not depend on when it is drawn")
    }

    func testReceiptAgeNeverTurnsAPlayingTVIntoAPausedCard() {
        XCTAssertTrue(MobileRemoteActivityContent.isPlaying(moving: true, seconds: 900, confirmation: nil))
        XCTAssertFalse(MobileRemoteActivityContent.isPlaying(moving: false, seconds: 900, confirmation: nil),
                       "a pause the TV wrote, or one this phone just sent, shows as paused")
        XCTAssertFalse(MobileRemoteActivityContent.isPlaying(moving: true, seconds: nil, confirmation: nil))
    }

    func testRemotePlaybackRetentionIsInclusiveAndBoundsTheStaleTickTail() {
        let written = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(RemotePlays.isFresh(
            written, now: written.addingTimeInterval(75), maximumAge: RemotePlays.liveRetention
        ))
        XCTAssertFalse(RemotePlays.isFresh(
            written, now: written.addingTimeInterval(75.001), maximumAge: RemotePlays.liveRetention
        ))
        let additionalStaleSeconds = RemotePlays.liveRetention - 45
        XCTAssertEqual(additionalStaleSeconds, 30)
        XCTAssertEqual(additionalStaleSeconds / MobileRemotePlaybackPresentation.tickInterval, 120,
                       "the accepted stale tail is bounded to 120 four-Hz callbacks per mounted surface")
    }

    /// The owner's report: Play on the card started its clock while the sleeping TV did nothing. A command the TV
    /// has not confirmed, or never answered, must not run the card's clock.
    func testUnconfirmedPlayNeverRunsTheCardClock() {
        let deadline = Date(timeIntervalSince1970: 10_006)
        XCTAssertFalse(MobileRemoteActivityContent.isPlaying(
            moving: true, seconds: 900, confirmation: .awaiting(deadline: deadline)))
        XCTAssertFalse(MobileRemoteActivityContent.isPlaying(
            moving: true, seconds: 900, confirmation: .waking(deadline: deadline)))
        XCTAssertFalse(MobileRemoteActivityContent.isPlaying(moving: true, seconds: 900, confirmation: .unanswered))
    }

    /// iOS may suspend the app straight after the intent, so a pending card must turn itself into "didn't respond"
    /// at the deadline rather than stay pending (or playing) until the app next runs.
    func testPendingCardGoesStaleAtTheDeadlineAndThenSaysTheTVDidNotRespond() {
        let now = Date(timeIntervalSince1970: 10_000)
        let until = now.addingTimeInterval(6)
        let english = Locale(identifier: "en-US")
        let notices = MobileRemoteActivityContent.notices(for: .awaiting(deadline: until), locale: english)
        let pending = DenRemotePlaybackAttributes.ContentState(
            title: "Example", episode: nil, targetName: "TV", fraction: 0.25, elapsedSeconds: 900,
            durationSeconds: 3_600, isPlaying: false, observedAt: now,
            pending: .init(playing: true, until: until), notice: notices.notice, staleNotice: notices.stale
        )
        XCTAssertEqual(MobileRemoteActivityContent.staleDate(for: pending, now: now), until)
        XCTAssertTrue(pending.shownPlaying, "the button shows the Play just pressed")
        XCTAssertFalse(pending.isPlaying, "the card's timer views run only for a play the TV reported")
        XCTAssertEqual(pending.notice(isStale: false), "Waiting for your TV…")
        XCTAssertEqual(pending.notice(isStale: true), "Your TV didn’t respond")
        XCTAssertEqual(MobileRemoteActivityContent.notices(for: .waking(deadline: until), locale: english).notice,
                       "Waking your TV…")
        XCTAssertEqual(MobileRemoteActivityContent.notices(for: .unanswered, locale: english).notice,
                       "Your TV didn’t respond")
        let confirmed = MobileRemoteActivityContent.notices(for: nil, locale: english)
        XCTAssertNil(confirmed.notice)
        XCTAssertNil(confirmed.stale)
    }

    func testRemoteNoticesAreTranslated() {
        for language in ["es", "sv"] {
            let locale = Locale(identifier: language)
            for confirmation: PairedLibrarySession.RemotePlayback.Confirmation in [
                .awaiting(deadline: .now), .waking(deadline: .now), .unanswered,
            ] {
                let english = MobileRemoteActivityContent.notices(for: confirmation, locale: Locale(identifier: "en"))
                XCTAssertNotEqual(MobileRemoteActivityContent.notices(for: confirmation, locale: locale).notice,
                                  english.notice, "\(language) \(confirmation)")
            }
        }
    }

    /// A card written by the previous build has none of the pending fields and must still decode.
    func testCardFromThePreviousBuildStillDecodes() throws {
        let old = #"{"title":"Example","targetName":"TV","isPlaying":true,"observedAt":0}"#
        let state = try JSONDecoder().decode(DenRemotePlaybackAttributes.ContentState.self, from: Data(old.utf8))
        XCTAssertNil(state.pending)
        XCTAssertTrue(state.shownPlaying)
    }

    /// The owner's 2026-11-18 evening: the card was written for S1E2 at 848 s of 1696 s, iOS then suspended Den, the TV
    /// played on into S1E3, and nothing could update the card until Den was opened 28 minutes later. Through
    /// E2's end the card counts down on its own; past it the TV is somewhere this card cannot know (the next episode,
    /// the menu), so it must stop showing a time rather than sit at 0:00 while the TV plays.
    func testPlayingCardShowsNoTimeOnceTheTitleItWasWrittenForHasEnded() {
        let written = Date(timeIntervalSince1970: 1_000_000)
        let episodeTwo = DenRemotePlaybackAttributes.ContentState(
            title: "Example", episode: "S1 · E2", targetName: "TV", fraction: 848.0 / 1_696,
            elapsedSeconds: 848, durationSeconds: 848 / (848.0 / 1_696), isPlaying: true, observedAt: written
        )
        let ends = written.addingTimeInterval(848)
        XCTAssertEqual(episodeTwo.remainingTime(now: written.addingTimeInterval(30)), .countdown(ends: ends),
                       "mid-episode, ActivityKit runs the countdown with no app updates")
        XCTAssertEqual(MobileRemoteActivityContent.staleDate(for: episodeTwo, now: written), ends,
                       "the card is redrawn when E2 ends")
        // 22:29: E3 is 912 s in on the TV; the card still holds E2.
        XCTAssertEqual(episodeTwo.remainingTime(now: written.addingTimeInterval(848 + 15 * 60 + 912)), .unknown)
        XCTAssertEqual(episodeTwo.remainingTime(now: ends), .unknown)
    }

    func testPausedCardKeepsItsStillRemainingTime() {
        let paused = card(playing: false, observed: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(paused.remainingTime(now: Date(timeIntervalSince1970: 100_000)), .fixed(seconds: 2_700))
    }

    func testPlayingCardGoesStaleWhenTheTitleWouldEnd() {
        let now = Date(timeIntervalSince1970: 10_000)
        let observed = now.addingTimeInterval(-30)
        XCTAssertEqual(MobileRemoteActivityContent.staleDate(for: card(playing: true, observed: observed), now: now),
                       observed.addingTimeInterval(2_700))
        XCTAssertEqual(MobileRemoteActivityContent.staleDate(
            for: card(playing: true, elapsed: 0, duration: 20 * 60 * 60, observed: now), now: now),
            now.addingTimeInterval(4 * 60 * 60), "capped")
        XCTAssertEqual(MobileRemoteActivityContent.staleDate(
            for: card(playing: true, duration: nil, observed: now), now: now),
            now.addingTimeInterval(4 * 60 * 60), "no duration: the cap")
        XCTAssertEqual(MobileRemoteActivityContent.staleDate(
            for: card(playing: true, elapsed: 3_600, observed: observed), now: now),
            now.addingTimeInterval(60), "never stale the moment it is written")
    }

    func testPausedCardGoesStaleWithTheControlWindow() {
        let now = Date(timeIntervalSince1970: 10_000)
        let observed = now.addingTimeInterval(-120)
        XCTAssertEqual(MobileRemoteActivityContent.staleDate(for: card(playing: false, observed: observed), now: now),
                       observed.addingTimeInterval(RemotePlays.controlRetention))
    }

    func testCardPlayPauseSendsWhatTheCardShowed() {
        XCTAssertEqual(MobileRemoteTransport(.setRemotePlayback(playing: false)),
                       MobileRemoteTransport(action: .pause, offsetSeconds: nil))
        XCTAssertEqual(MobileRemoteTransport(.setRemotePlayback(playing: true)),
                       MobileRemoteTransport(action: .play, offsetSeconds: nil))
        XCTAssertEqual(MobileRemoteTransport(.skipRemoteBackward), MobileRemoteTransport(action: .skip, offsetSeconds: -10))
        XCTAssertEqual(MobileRemoteTransport(.skipRemoteForward), MobileRemoteTransport(action: .skip, offsetSeconds: 10))
        XCTAssertNil(MobileRemoteTransport(.openRemote))
    }

    func testWidgetSnapshotContainsOnlyDisplaySafeFields() throws {
        let item = DenWidgetSnapshot.Item(
            title: "Example", subtitle: "Continue watching", url: URL(string: "den://media?id=1")!,
            progress: 0.5
        )
        let data = try JSONEncoder().encode(DenWidgetSnapshot(items: [item], updatedAt: .distantPast))
        let decoded = try JSONDecoder().decode(DenWidgetSnapshot.self, from: data)
        XCTAssertEqual(decoded.items, [item])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("credential"))
    }

    @MainActor
    func testExternalPublicationPersistsWidgetAndReloadsItsTimeline() async throws {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        let records = [fixture.record(title: "Current title")]

        await fixture.owner.publish(
            records: records, language: .english, authority: "profile-a"
        )

        XCTAssertEqual(fixture.store.read()?.items.first?.title, "Current title",
                       "read back through the same durable store used by the widget process")
        XCTAssertEqual(fixture.spotlight.successfulTitles, [["Current title"]])
        XCTAssertEqual(fixture.timeline.reloadCount, 2,
                       "authority replacement clears once, then the new snapshot becomes visible")

        await fixture.owner.publish(
            records: records, language: .english, authority: "profile-a"
        )
        XCTAssertEqual(fixture.spotlight.deleteAttempts, 1,
                       "an unchanged successful foreground publication skips redundant Spotlight I/O")
    }

    @MainActor
    func testWidgetPublicationSurvivesSpotlightFailureAndForegroundRetry() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        fixture.spotlight.failNextIndex = true
        let records = [fixture.record(title: "Retryable title")]

        await fixture.owner.publish(records: records, language: .english, authority: "profile-a")
        XCTAssertEqual(fixture.store.read()?.items.first?.title, "Retryable title")
        XCTAssertTrue(fixture.spotlight.successfulTitles.isEmpty,
                      "Spotlight failure must not roll back the independently durable widget snapshot")

        await fixture.owner.publish(records: records, language: .english, authority: "profile-a")
        XCTAssertEqual(fixture.spotlight.successfulTitles, [["Retryable title"]])
        XCTAssertEqual(fixture.timeline.reloadCount, 2,
                       "a Spotlight-only retry does not wake WidgetKit for unchanged display state")
    }

    @MainActor
    func testSpotlightDeleteFailureRemainsRetryable() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        fixture.spotlight.deleteFailuresRemaining = 1
        let records = [fixture.record(title: "Retry after delete")]
        await fixture.owner.publish(records: records, language: .english, authority: "profile-a")
        XCTAssertTrue(fixture.spotlight.successfulTitles.isEmpty)
        await fixture.owner.publish(records: records, language: .english, authority: "profile-a")
        XCTAssertEqual(fixture.spotlight.deleteAttempts, 2)
        XCTAssertEqual(fixture.spotlight.successfulTitles, [["Retry after delete"]])
    }
    @MainActor
    func testForgetClearsWidgetBeforeHeldSpotlightPublicationFinishes() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        fixture.spotlight.holdNextIndex = true
        let publication = Task {
            await fixture.owner.publish(
                records: [fixture.record(title: "Forgotten title")], language: .english, authority: "profile-a"
            )
        }
        await fixture.spotlight.waitForIndexAttempt()

        fixture.owner.retire()
        XCTAssertNil(fixture.store.read(), "forget clears the widget synchronously")
        fixture.spotlight.releaseHeldIndex()
        await publication.value
        await fixture.owner.synchronize()

        XCTAssertNil(fixture.store.read())
        XCTAssertEqual(fixture.spotlight.events.last, "delete",
                       "serialized cleanup is the final OS mutation after an already-accepted stale index")
    }

    @MainActor
    func testFailedRetirementRetriesOncePerBoundaryUntilCleanupSucceeds() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        await fixture.owner.publish(
            records: [fixture.record(title: "Retired title")], language: .english, authority: "profile-a"
        )
        fixture.spotlight.deleteFailuresRemaining = 1

        fixture.owner.retire()
        await fixture.owner.synchronize()
        XCTAssertNil(fixture.store.read())
        XCTAssertEqual(fixture.spotlight.deleteAttempts, 2)

        fixture.spotlight.holdNextDelete = true
        fixture.owner.retire()
        fixture.owner.retire()
        await fixture.spotlight.waitForDeleteAttempt(3)
        fixture.owner.retire()
        await Task.yield()
        XCTAssertEqual(fixture.spotlight.deleteAttempts, 3,
                       "repeated lifecycle callbacks coalesce while one cleanup retry is pending")
        fixture.spotlight.releaseHeldDelete()
        await fixture.owner.synchronize()

        fixture.owner.retire()
        await fixture.owner.synchronize()
        XCTAssertEqual(fixture.spotlight.deleteAttempts, 3,
                       "a successful cleanup stops retrying until a new authority is retired")
        XCTAssertNil(fixture.store.read())
    }

    @MainActor
    func testRelaunchRetriesFailedRetirementWithWidgetStillAbsent() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        await fixture.owner.publish(
            records: [fixture.record(title: "Pre-relaunch title")], language: .english, authority: "profile-a"
        )
        fixture.spotlight.deleteFailuresRemaining = 1
        fixture.owner.retire()
        await fixture.owner.synchronize()
        XCTAssertNil(fixture.store.read())
        fixture.relaunchOwner()
        fixture.owner.retire()
        XCTAssertNil(fixture.store.read(), "startup retirement keeps the widget synchronously absent")
        await fixture.owner.synchronize()
        XCTAssertEqual(fixture.spotlight.deleteAttempts, 3)
        XCTAssertEqual(fixture.spotlight.events.last, "delete")
        XCTAssertNil(fixture.store.read())
    }
    @MainActor
    func testProfileReplacementPublishesOnlyTheNewestDurableAuthorityLast() async {
        let fixture = ExternalPublicationFixture()
        defer { fixture.removePersistentDomain() }
        fixture.spotlight.holdNextIndex = true
        let oldPublication = Task {
            await fixture.owner.publish(
                records: [fixture.record(title: "Old profile")], language: .english, authority: "profile-a"
            )
        }
        await fixture.spotlight.waitForIndexAttempt()

        fixture.spotlight.deleteFailuresRemaining = 1
        fixture.owner.retire()
        XCTAssertNil(fixture.store.read())
        let replacement = Task {
            await fixture.owner.publish(
                records: [fixture.record(title: "New profile")], language: .english, authority: "profile-b"
            )
        }
        fixture.spotlight.releaseHeldIndex()
        await oldPublication.value
        await replacement.value
        await fixture.owner.synchronize()

        XCTAssertEqual(fixture.store.read()?.items.first?.title, "New profile")
        XCTAssertEqual(fixture.spotlight.successfulTitles.last, ["New profile"])
        XCTAssertEqual(fixture.spotlight.events.suffix(2), ["index-start:New profile", "index-finish:New profile"])
    }
}
