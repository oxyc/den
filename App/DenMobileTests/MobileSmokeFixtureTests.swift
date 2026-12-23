@testable import Den
import XCTest

@MainActor
final class MobileSmokeFixtureTests: XCTestCase {
    func testFixtureRequiresExplicitTestEnvironment() {
        XCTAssertNil(MobileSmokeFixture.requested(
            arguments: ["Den", "--mobile-smoke-fixture", "owner"], environment: [:]
        ))
        XCTAssertNil(MobileSmokeFixture.requested(
            arguments: ["Den", "--mobile-smoke-fixture", "unknown"],
            environment: ["DEN_MOBILE_UI_TESTING": "1"]
        ))
        XCTAssertEqual(
            MobileSmokeFixture.requested(
                arguments: ["Den", "--mobile-smoke-fixture", "owner"],
                environment: ["DEN_MOBILE_UI_TESTING": "1"]
            ),
            .owner
        )
    }

    func testAuthoritySwitchClearsCapturedDetailAndSearch() {
        let model = MobileSmokeFixtureModel(fixture: .owner)
        model.searchQuery = "fixture"
        model.search()
        model.presentedTitle = "Fixture Film"
        model.toggleWatchlist()

        model.switchAuthority(to: .kid)

        XCTAssertEqual(model.authority, .kid)
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertNil(model.presentedTitle)
        XCTAssertTrue(model.isWatchlisted, "profile changes clear retained UI, not the library mutation")
        XCTAssertFalse(model.canControlPlayback, "profile changes must invalidate the prior session capability")
        XCTAssertFalse(model.canAdministerDevices)
        XCTAssertEqual(model.availableTargetSummary, "None")
    }

    func testPlaybackControlPolicyIsDeterministic() {
        XCTAssertFalse(MobileSmokeFixtureModel(fixture: .local).canControlPlayback)
        XCTAssertTrue(MobileSmokeFixtureModel(fixture: .owner).canControlPlayback)
        XCTAssertTrue(MobileSmokeFixtureModel(fixture: .kid).canControlPlayback)
        XCTAssertTrue(MobileSmokeFixtureModel(fixture: .owner).canAdministerDevices)
        XCTAssertFalse(MobileSmokeFixtureModel(fixture: .kid).canAdministerDevices)
    }

    func testEpisodeTapPlaysAndMutationsPreserveExactEpisode() {
        let model = MobileSmokeFixtureModel(fixture: .owner)

        model.playEpisode(2)
        XCTAssertEqual(model.episodePlaybackStatus, "Playing Season 1, Episode 2")
        model.markSelectedEpisodeSeen()
        XCTAssertEqual(model.selectedEpisodeLabel, "Season 1, Episode 2")
        XCTAssertEqual(model.watchedSummary, "1 of 3 seen")

        model.markSeriesSeen()
        XCTAssertEqual(model.watchedSummary, "3 of 3 seen")
        model.unwatchSeries()
        XCTAssertEqual(model.watchedSummary, "0 of 3 seen")
        XCTAssertEqual(model.selectedEpisodeLabel, "Season 1, Episode 2")
    }

    func testTransportTargetsExactNamedDevice() {
        let model = MobileSmokeFixtureModel(fixture: .kid)

        model.controlPlayback("Paused")
        XCTAssertEqual(model.playbackStatus, "Paused")
        XCTAssertEqual(model.lastPlaybackTarget, "Living Room TV")

        model.switchPlaybackTarget()
        XCTAssertEqual(model.playbackTarget, "Bedroom TV")
        XCTAssertEqual(model.lastPlaybackTarget, "Bedroom TV")
        XCTAssertEqual(model.playbackStatus, "Playing")
    }

    func testNativePlaybackFixtureRequiresSourceAndRetainsResumePresentation() {
        let model = MobileSmokeFixtureModel(fixture: .playback)
        XCTAssertTrue(model.nativePlaybackAvailable)
        XCTAssertEqual(model.nativePlaybackStatus, "Ready at 18:42")

        model.toggleNativePlayback()
        XCTAssertEqual(model.nativePlaybackStatus, "Ready at 18:42", "no source must fail closed")
        model.selectNativeSource("1080p · Direct")
        model.toggleNativePlayback()
        XCTAssertEqual(model.nativePlaybackStatus, "Playing")
        model.toggleNativePlayback()
        XCTAssertEqual(model.nativePlaybackStatus, "Paused at 18:42")
        model.toggleNativeSubtitles()
        XCTAssertEqual(model.nativeSubtitleTrack, "Off")
    }
}
