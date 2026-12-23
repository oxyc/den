@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import SwiftUI
import Testing
import UIKit
// Mounted production-path lifecycle regressions deliberately keep their fixtures beside the journeys they audit.
// swiftlint:disable file_length

@MainActor
extension MobilePresentationActivityTests {
    @Test("real trailer wrapper counts prepare, play, and pause only on lifecycle transitions")
    func trailerWorkCounts() throws {
        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }

        let candidate = try #require(URL(string: "https://example.invalid/trailer.mp4"))
        let player = MobileTrailerCandidatePlayer(candidates: [candidate], auditSurface: "integration-detail")
        #expect(player.player.automaticallyWaitsToMinimizeStalling,
                "mobile and tvOS both let AVPlayer resume progressive trailer delivery")
        player.play()
        player.play()
        player.pause()
        player.pause()

        #expect(events.filter { $0.operation == .prepare }.count == 1)
        #expect(events.filter { $0.operation == .play }.count == 1)
        #expect(events.filter { $0.operation == .pause }.count == 1)
        #expect(events.allSatisfy { $0.surface == "integration-detail" })
    }

    /// The same fixture list as the tvOS `TrailerPlayerModel` test: both players select through DenKit's
    /// `TrailerCandidateCursor`, so both must settle on the landscape file.
    @Test("trailer selection skips a refused, a failed and a portrait candidate and plays the landscape one")
    func trailerSelectionMatchesTV() async throws {
        let bundle = Bundle(for: PresentationActivityBundleToken.self)
        let refused = FileManager.default.temporaryDirectory.appendingPathComponent("refused-\(UUID()).mp4")
        RefusedTrailers.shared.record(refused)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID()).mp4")
        let portrait = try #require(bundle.url(forResource: "portrait", withExtension: "mp4"))
        let landscape = try #require(bundle.url(forResource: "sample", withExtension: "mp4"))

        let player = MobileTrailerCandidatePlayer(
            candidates: [refused, missing, portrait, landscape], auditSurface: "selection")
        player.play()
        #expect(await waitUntil(timeout: .seconds(10)) { player.currentCandidate == landscape })
        // The landscape file's own shape read completes without moving on.
        try await Task.sleep(for: .milliseconds(500))
        #expect(player.currentCandidate == landscape)
        #expect(!player.failed)
        #expect(RefusedTrailers.shared.playable([missing, portrait]) == [portrait],
                "a failed item is refused for the session; a portrait one is only skipped")
        player.suspend()
    }

    @Test("trailer suspension cancels held asset preparation and recreates the item lazily")
    func trailerSuspensionReleasesPreparation() async throws {
        let candidate = try #require(Bundle(for: PresentationActivityBundleToken.self)
            .url(forResource: "sample", withExtension: "mp4"))
        let boundary = HeldMobileMediaSelectionBoundary()
        let player = MobileTrailerCandidatePlayer(candidates: [candidate], auditSurface: "carousel")
        player.beforeMediaSelectionLoad = { await boundary.wait() }

        player.play()
        let firstItem = try #require(player.player.currentItem)
        #expect(await waitUntil { boundary.waiting })
        player.suspend()
        #expect(player.player.currentItem == nil,
                "a covered or non-current slide must detach its decoder and buffered item")
        boundary.release()
        try await Task.sleep(for: .milliseconds(100))
        #expect(player.player.currentItem == nil, "canceled media-selection work must not reattach the old item")

        player.play()
        let restartedItem = try #require(player.player.currentItem)
        #expect(restartedItem !== firstItem, "returning to the slide must prepare a fresh lazy item")
        player.suspend()
        #expect(player.player.currentItem == nil)
    }

    @Test("terminal trailer failure tears down held item preparation before fallback drops the wrapper")
    func terminalTrailerFailureReleasesPreparation() async throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-trailer-\(UUID().uuidString).mp4")
        let boundary = HeldMobileMediaSelectionBoundary()
        let player = MobileTrailerCandidatePlayer(candidates: [missing], auditSurface: "failure")
        player.beforeMediaSelectionLoad = { await boundary.wait() }

        player.play()
        #expect(await waitUntil { boundary.waiting })
        #expect(await waitUntil(timeout: .seconds(3)) { player.failed })
        #expect(player.player.currentItem == nil)
        #expect(!player.retainsItemPreparation,
                "terminal exhaustion must clear tasks, item observations, notifications, and the current item")
        boundary.release()
    }

    @Test("fullscreen dismissal restores ambient policy instead of leaving muted playback running")
    func fullscreenDismissalReconcilesAmbientPolicy() throws {
        let candidate = try #require(URL(string: "https://example.invalid/fullscreen-policy.mp4"))
        let playback = MobileDetailTrailerPlayback()
        playback.accept(.inline([candidate]), identity: "fullscreen", ambientAllowed: false)
        let trailer = try #require(playback.explicitPlayer())
        trailer.play()
        playback.reconcileAfterExplicitPlayback(ambientAllowed: false, presentationActive: true)
        #expect(trailer.player.rate == 0, "autoplay-off or Reduce Motion must pause after fullscreen dismissal")
        playback.reconcileAfterExplicitPlayback(ambientAllowed: true, presentationActive: true)
        playback.reconcileAfterExplicitPlayback(ambientAllowed: false, presentationActive: true)
        #expect(trailer.player.rate == 0)
        playback.reconcileAfterExplicitPlayback(ambientAllowed: true, presentationActive: false)
        #expect(trailer.player.currentItem == nil, "covering the route must fully suspend explicit preparation")
    }

    @Test("an audible trailer holds the playback audio session only while it plays")
    func audibleTrailerOwnsAudioSession() throws {
        var events: [String] = []
        let ownership = MobileAudioSessionOwnership(
            activate: { events.append("activate") }, deactivate: { events.append("deactivate") }
        )
        let candidate = try #require(URL(string: "https://example.invalid/audible-trailer.mp4"))
        let trailer = MobileTrailerCandidatePlayer(
            candidates: [candidate], auditSurface: "audio", audioSession: ownership
        )

        trailer.play()
        #expect(events.isEmpty, "silent ambient playback must not take the session from other apps' audio")
        trailer.setAudible(true)
        #expect(events == ["activate"], "sound must claim .playback; .soloAmbient obeys the silent switch")
        #expect(!trailer.player.isMuted)
        trailer.pause()
        #expect(events == ["activate", "deactivate"])
        trailer.play()
        #expect(events == ["activate", "deactivate", "activate"])
        trailer.suspend()
        #expect(events == ["activate", "deactivate", "activate", "deactivate"])
        #expect(!trailer.audible && trailer.player.isMuted, "a trailer left for another page comes back silent")
        trailer.play()
        #expect(events.count == 4)
    }

    @Test("fullscreen continues the buffered item with sound and closes back to silence")
    func fullscreenContinuesAmbientItem() throws {
        let candidate = try #require(Bundle(for: PresentationActivityBundleToken.self)
            .url(forResource: "sample", withExtension: "mp4"))
        let playback = MobileDetailTrailerPlayback()
        playback.accept(.inline([candidate]), identity: "fullscreen-hold", ambientAllowed: true)
        let trailer = try #require(playback.trailer)
        let ambientItem = try #require(trailer.player.currentItem)
        #expect(trailer.player.isMuted)

        #expect(playback.beginFullscreen())
        #expect(trailer.player.currentItem === ambientItem,
                "the cover must continue the warm item, not refetch the master and start cold")
        #expect(trailer.audible && !trailer.player.isMuted, "fullscreen plays with sound")

        playback.endFullscreen(ambientAllowed: true, presentationActive: true)
        #expect(!trailer.audible && trailer.player.isMuted, "closing fullscreen returns the hero to silence")
        #expect(trailer.player.currentItem === ambientItem)
        playback.suspend()
    }

    @Test("the detail bundle's TMDB key arriving late neither re-resolves nor replaces the playing trailer")
    func lateTMDBKeyKeepsTrailer() async throws {
        let candidate = try #require(Bundle(for: PresentationActivityBundleToken.self)
            .url(forResource: "sample", withExtension: "mp4"))
        var resolutions: [String?] = []
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            trailerResolution: { _, key in
                resolutions.append(key)
                return .inline([candidate])
            },
            testingLibrarySeed: []
        )
        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }
        let host = LateTrailerKeyHost()
        let item = MediaItem(
            identifier: MediaIdentifier(519_300, .movie), title: "Late key", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: LateTrailerKeyView(
            state: state, item: item, host: host
        ))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(await waitUntil { events.contains { $0.operation == .play && $0.surface == "detail" } })
        host.tmdbKey = "late-youtube-key"
        try await Task.sleep(for: .milliseconds(300))
        #expect(resolutions == [nil], "a late TMDB key must not resolve the same title's trailer again")
        #expect(events.filter { $0.operation == .prepare && $0.surface == "detail" }.count == 1,
                "one title, one AVPlayerItem: a second item refetches the master and starts a silent player")
        #expect(events.filter { $0.operation == .pause && $0.surface == "detail" }.isEmpty)
    }

    @Test("the inline speaker turns sound on for a player it has to create")
    func inlineUnmuteCreatesAudiblePlayer() throws {
        let candidate = try #require(URL(string: "https://example.invalid/unmute-trailer.mp4"))
        let playback = MobileDetailTrailerPlayback()
        playback.accept(.inline([candidate]), identity: "unmute", ambientAllowed: false)
        #expect(playback.trailer == nil, "autoplay off defers the player until an explicit action")

        playback.toggleSound()
        let trailer = try #require(playback.trailer)
        #expect(trailer.audible && !trailer.player.isMuted)
        #expect(trailer.player.currentItem != nil, "turning sound on starts playback")
        playback.toggleSound()
        #expect(!trailer.audible && trailer.player.isMuted)
        #expect(trailer.player.currentItem != nil, "muting leaves a playing trailer playing")
        playback.suspend()
    }

    @Test("Detail picker and warning sheets suspend retained trailer work and resume lazily")
    func detailSheetCoverageSuspendsTrailer() throws {
        let candidate = try #require(Bundle(for: PresentationActivityBundleToken.self)
            .url(forResource: "sample", withExtension: "mp4"))
        let playback = MobileDetailTrailerPlayback()
        playback.accept(.inline([candidate]), identity: "sheet-detail", ambientAllowed: true)
        let trailer = try #require(playback.trailer)
        let firstItem = try #require(trailer.player.currentItem)

        let covered = MobileDetailPresentationCoverage.activity(
            base: .active, modalPresented: true
        )
        #expect(!covered.allowsWork)
        if !covered.allowsWork { playback.suspend() }
        #expect(trailer.player.currentItem == nil,
                "source, download, and warning sheets must detach the retained Detail item")

        let dismissed = MobileDetailPresentationCoverage.activity(
            base: .active, modalPresented: false
        )
        #expect(dismissed.allowsWork)
        #expect(playback.reconcile(identity: "sheet-detail", ambientAllowed: true))
        #expect(trailer.player.currentItem !== firstItem,
                "sheet dismissal should lazily create one fresh item without resolving again")
        playback.suspend()
    }

    @Test("Detail trailer policy defers preparation and reconciles without another resolve")
    func detailTrailerPolicyLifecycle() throws {
        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }

        let candidate = try #require(URL(string: "https://example.invalid/policy-trailer.mp4"))
        let playback = MobileDetailTrailerPlayback()
        let identity = "policy-detail"
        MobilePresentationWorkAudit.record(.resolve, surface: "detail")
        playback.accept(.inline([candidate]), identity: identity, ambientAllowed: false)

        #expect(!MobileDetailTrailerPolicy.allowsAmbient(autoplay: false, reduceMotion: false))
        #expect(!MobileDetailTrailerPolicy.allowsAmbient(autoplay: true, reduceMotion: true))
        #expect(events.filter { $0.operation == .prepare || $0.operation == .play }.isEmpty)
        #expect(playback.reconcile(identity: identity, ambientAllowed: false))

        #expect(MobileDetailTrailerPolicy.allowsAmbient(autoplay: true, reduceMotion: false))
        #expect(playback.reconcile(identity: identity, ambientAllowed: true))
        #expect(playback.reconcile(identity: identity, ambientAllowed: true))
        #expect(events.filter { $0.operation == .prepare }.count == 1)
        #expect(events.filter { $0.operation == .play }.count == 1)

        #expect(playback.reconcile(identity: identity, ambientAllowed: false))
        #expect(playback.reconcile(identity: identity, ambientAllowed: false))
        #expect(events.filter { $0.operation == .pause }.count == 1)
        #expect(playback.reconcile(identity: identity, ambientAllowed: true))
        #expect(events.filter { $0.operation == .prepare }.count == 2,
                "resuming after suspension must lazily create one fresh item")
        #expect(events.filter { $0.operation == .play }.count == 2)
        #expect(events.filter { $0.operation == .resolve }.count == 1)
    }

    @Test("actual shell rejects a held detail result after switching through Settings")
    // This is one deliberate end-to-end journey across retained navigation, overlay, and scene owners.
    // swiftlint:disable:next function_body_length
    func actualShellLateDetailJourney() async throws {
        let candidate = try #require(Bundle(for: PresentationActivityBundleToken.self)
            .url(forResource: "sample", withExtension: "mp4"))
        let answer = HeldMobileTrailerAnswer(answer: .inline([candidate]))
        let item = MediaItem(
            identifier: MediaIdentifier(519, .movie), title: "Retained detail", overview: "",
            posterPath: "/retained.jpg", backdropPath: "/retained-wide.jpg",
            voteAverage: 7, releaseDate: nil
        )
        let record = LibraryRecord(
            id: item.identifier, status: .watchlist, addedAt: Date(), title: item.title,
            posterPath: item.posterPath, at: Date()
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            trailerResolution: { _, _ in await answer.resolve() }, testingLibrarySeed: [record]
        )
        let library = try #require(state.library)
        await library.refresh()
        let router = MobileRouter()
        router.compactSelection = .movies
        router.showDetail(item)

        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }
        let harness = MobilePresentationShellHarness()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobilePresentationShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        try await Task.sleep(for: .milliseconds(300))
        #expect(events.filter { $0.operation == .resolve && $0.surface == "detail" }.count == 1)
        router.compactSelection = .settings
        try await Task.sleep(for: .milliseconds(100))
        answer.release()
        try await Task.sleep(for: .milliseconds(300))
        #expect(events.filter { $0.operation == .prepare && $0.surface == "detail" }.isEmpty,
                "the result released after departure must not construct an AVPlayerItem")
        #expect(events.filter { $0.operation == .play && $0.surface == "detail" }.isEmpty)

        router.compactSelection = .movies
        try await Task.sleep(for: .milliseconds(500))
        #expect(events.filter { $0.operation == .prepare && $0.surface == "detail" }.count == 1)
        #expect(events.filter { $0.operation == .play && $0.surface == "detail" }.count == 1)
        let coveringPlayer = coverSession(state: state, library: library, item: item)
        state.nativePlayback.player = coveringPlayer
        #expect(await waitUntil {
            events.filter { $0.operation == .pause && $0.surface == "detail" }.count == 1
        })
        let coveredEvents = events
        try await Task.sleep(for: .milliseconds(150))
        for operation in [MobilePresentationWorkAudit.Operation.resolve, .prepare, .play] {
            #expect(events.filter { $0.operation == operation }.count
                    == coveredEvents.filter { $0.operation == operation }.count)
        }
        state.nativePlayback.dismissPlayer()
        #expect(await waitUntil {
            events.filter { $0.operation == .play && $0.surface == "detail" }.count == 2
        })
        harness.scenePhase = .background
        #expect(await waitUntil {
            events.filter { $0.operation == .pause && $0.surface == "detail" }.count == 2
        })
        harness.scenePhase = .active
        #expect(await waitUntil {
            events.filter { $0.operation == .play && $0.surface == "detail" }.count == 3
        })
        router.compactSelection = .series
        #expect(await waitUntil {
            events.filter { $0.operation == .pause && $0.surface == "detail" }.count == 3
        })
    }

    @Test("actual shell coalesces covered Browse revisions without pausing continuity owners")
    // Keeping setup, covered mutations, and return assertions together proves they share the mounted shell instance.
    // swiftlint:disable:next function_body_length
    func actualShellPlayerCoverCoalescesBrowse() async throws {
        let retained = MediaItem(
            identifier: MediaIdentifier(519_100, .movie), title: "Retained browse", overview: "",
            posterPath: "/retained-browse.jpg", backdropPath: "/retained-browse-wide.jpg",
            voteAverage: 7, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            trailerResolution: { _, _ in .none },
            testingLibrarySeed: [LibraryRecord(
                id: retained.identifier, status: .watchlist, addedAt: Date(), title: retained.title,
                posterPath: retained.posterPath, at: Date()
            )]
        )
        let library = try #require(state.library)
        await library.refresh()
        let router = MobileRouter()
        router.compactSelection = .movies
        let retainedScroll = CGPoint(x: 0, y: 519.25)
        router.rememberSettledScrollOffset(retainedScroll, for: "browse:movies:vertical")
        let harness = MobilePresentationShellHarness()

        var syncHandoffs = 0
        library.onChange = { syncHandoffs += 1 }
        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobilePresentationShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer {
            state.nativePlayback.dismissPlayer()
            window.isHidden = true
        }

        #expect(await waitUntil {
            events.filter { $0.operation == .derivedBuild && $0.surface == "browse-movie" }.count == 1
        }, "the production Browse surface must admit one initial presentation build")
        let player = coverSession(state: state, library: library, item: retained)
        state.nativePlayback.player = player
        #expect(await waitUntil { player.phase == .playing })
        try await Task.sleep(for: .milliseconds(100))
        let coveredEvents = events

        let newest = (1...3).map { index in
            MediaItem(
                identifier: MediaIdentifier(519_100 + index, .movie), title: "Covered revision \(index)",
                overview: "", posterPath: "/covered-\(index).jpg", backdropPath: nil,
                voteAverage: Double(index), releaseDate: nil
            )
        }
        for item in newest { #expect(await library.addToWatchlist(item)) }
        #expect(await library.updateProgress(retained.identifier, to: 0.42, timeSeconds: 519))
        try await Task.sleep(for: .milliseconds(250))

        #expect(events.filter { $0.operation == .derivedBuild && $0.surface == "browse-movie" }.count
                == coveredEvents.filter { $0.operation == .derivedBuild && $0.surface == "browse-movie" }.count)
        for operation in [MobilePresentationWorkAudit.Operation.resolve, .prepare, .play] {
            #expect(events.filter { $0.operation == operation }.count
                    == coveredEvents.filter { $0.operation == operation }.count,
                    "native-player cover must admit no ambient \(operation.rawValue) work")
        }
        #expect(library.record(retained.identifier)?.progress.value == 0.42,
                "player progress ownership must remain writable while presentation is covered")
        #expect(syncHandoffs == 4,
                "each real library mutation must still reach the sync handoff while presentation is covered")
        #expect(router.settledScrollOffset(for: "browse:movies:vertical") == retainedScroll)

        let download = MobileDownloadCoordinator()
        await download.begin(
            item: newest[0], episode: nil, state: state, library: library,
            context: MobileContentContext(state: state, library: library)
        )
        guard case .unavailable = download.phase else {
            Issue.record("the real download owner did not run to its independent authorization boundary")
            return
        }

        state.nativePlayback.dismissPlayer()
        #expect(await waitUntil {
            events.filter { $0.operation == .derivedBuild && $0.surface == "browse-movie" }.count == 2
        }, "dismissing the real player must publish exactly one coalesced newest Browse build")
        try await Task.sleep(for: .milliseconds(200))
        #expect(events.filter { $0.operation == .derivedBuild && $0.surface == "browse-movie" }.count == 2)
        #expect(newest.allSatisfy { library.record($0.identifier) != nil })
        router.compactSelection = .series
        #expect(await waitUntil {
            events.filter { $0.operation == .derivedBuild && $0.surface == "browse-tv" }.count == 1
        })
        router.compactSelection = .movies
        try await Task.sleep(for: .milliseconds(200))
        #expect(events.filter { $0.operation == .derivedBuild && $0.surface == "browse-movie" }.count == 2,
                "Movies must not rebuild when its retained revision did not change during a Series round trip")
        #expect(router.settledScrollOffset(for: "browse:movies:vertical") == retainedScroll)
    }

    @Test("actual Browse retry canceled by player cover publishes once on return")
    // The separate XCUITest taps the real button; this holds its mounted retry task at the production load boundary.
    // swiftlint:disable:next function_body_length
    func actualBrowseRetryCoverRecovery() async throws {
        let retained = MediaItem(
            identifier: MediaIdentifier(519_201, .movie), title: "Retry cover", overview: "",
            posterPath: "/retry-cover.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: MobileProductionSmokeHTTP(),
            trailerResolution: { _, _ in .none },
            testingLibrarySeed: [LibraryRecord(
                id: retained.identifier, status: .watchlist, addedAt: Date(), title: retained.title,
                posterPath: retained.posterPath, at: Date()
            )]
        )
        let library = try #require(state.library)
        await library.refresh()
        let router = MobileRouter()
        router.compactSelection = .movies
        let harness = MobilePresentationShellHarness()
        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer {
            MobilePresentationWorkAudit.observer = nil
            MobilePresentationWorkAudit.beforePublication = nil
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobilePresentationShellHarnessView(
            state: state, library: library, router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer {
            state.nativePlayback.dismissPlayer()
            window.isHidden = true
        }

        #expect(await waitUntil(timeout: .seconds(4)) {
            events.contains { $0.operation == .publish && $0.surface == "browse-load-movie" }
        }, "the production Browse failure must settle its initial presentation")
        let initialPublications = events.filter {
            $0.operation == .publish && $0.surface == "browse-load-movie"
        }.count
        let initialBuilds = events.filter {
            $0.operation == .derivedBuild && $0.surface == "browse-movie"
        }.count
        let boundary = HeldMobileBoundary(target: "browse-load-movie")
        MobilePresentationWorkAudit.beforePublication = { await boundary.wait(surface: $0) }
        harness.browseRetryRevision = 1
        #expect(await waitUntil(timeout: .seconds(4)) { boundary.isWaiting })

        let player = coverSession(state: state, library: library, item: retained)
        state.nativePlayback.player = player
        #expect(await waitUntil { player.phase == .playing })
        boundary.release()
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter {
            $0.operation == .publish && $0.surface == "browse-load-movie"
        }.count == initialPublications, "covered retry must not publish Browse presentation")
        #expect(events.filter {
            $0.operation == .derivedBuild && $0.surface == "browse-movie"
        }.count == initialBuilds, "covered retry must not rebuild derived Browse presentation")

        state.nativePlayback.dismissPlayer()
        #expect(await waitUntil(timeout: .seconds(4)) {
            events.filter { $0.operation == .publish && $0.surface == "browse-load-movie" }.count
                == initialPublications + 1
        }, "the same retry must recover exactly once when Browse owns presentation again")
        try await Task.sleep(for: .milliseconds(250))
        #expect(events.filter {
            $0.operation == .publish && $0.surface == "browse-load-movie"
        }.count == initialPublications + 1)
    }

    @Test("mounted service hero retires old authority while its replacement loader is held")
    func mountedServiceHeroAuthorityReplacement() async throws {
        let old = serviceHeroItem(620_001, title: "Retired movie", type: .movie)
        let replacement = serviceHeroItem(620_002, title: "Authorized series", type: .tv)
        let oldResult = MobileServiceHeroResult(
            authority: "movies", items: [old], completed: true, failure: nil
        )
        let replacementResult = MobileServiceHeroResult(
            authority: "series", items: [replacement], completed: true, failure: nil
        )
        let model = MountedServiceHeroModel(authority: "movies", result: oldResult)
        let audit = MountedServiceHeroAudit()
        let loader = HeldServiceHeroLoader()
        let controller = UIHostingController(rootView: MountedServiceHeroHarness(model: model, audit: audit))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(await waitUntil { audit.visibleTitle == old.title && audit.warmStarts == [old.title] })
        let replacementLoad = Task { @MainActor in
            let result = await loader.load()
            model.result = result
        }
        #expect(await waitUntil { loader.waiting })

        model.authority = "series"
        #expect(await waitUntil {
            audit.visibleTitle == nil && audit.loading && audit.warmCancellations == [old.title]
        }, "authority-first replacement must remove the old link, accessibility value, and warm task")
        #expect(audit.accessibilityTitle == nil)
        #expect(audit.linkTitle == nil)
        #expect(model.result?.items.first?.identifier == old.identifier,
                "the held loader deliberately leaves old state retained behind the production authority gate")
        #expect(audit.warmStarts == [old.title], "the new authority cannot restart old-title warming")

        loader.release(replacementResult)
        await replacementLoad.value
        #expect(await waitUntil {
            audit.visibleTitle == replacement.title && audit.warmStarts == [old.title, replacement.title]
        })
        #expect(audit.accessibilityTitle == replacement.title)
        #expect(audit.linkTitle == replacement.title)
    }

}

@MainActor
@Observable
private final class LateTrailerKeyHost {
    var tmdbKey: String?
}

/// Mounts the production detail trailer with the TMDB key the detail bundle supplies after it loads.
private struct LateTrailerKeyView: View {
    let state: MobileAppState
    let item: MediaItem
    let host: LateTrailerKeyHost

    var body: some View {
        MobileDetailTrailer(state: state, item: item, tmdbKey: host.tmdbKey, artworkURL: nil, title: item.title)
            .frame(height: 280)
    }
}

@MainActor
private final class MountedServiceHeroModel: ObservableObject {
    @Published var authority: String
    @Published var result: MobileServiceHeroResult?

    init(authority: String, result: MobileServiceHeroResult?) {
        self.authority = authority
        self.result = result
    }
}

@MainActor
private final class MountedServiceHeroAudit {
    var visibleTitle: String?
    var accessibilityTitle: String?
    var linkTitle: String?
    var loading = false
    var warmStarts: [String] = []
    var warmCancellations: [String] = []
}

@MainActor
private final class HeldServiceHeroLoader {
    private var continuation: CheckedContinuation<MobileServiceHeroResult, Never>?
    private(set) var waiting = false

    func load() async -> MobileServiceHeroResult {
        waiting = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func release(_ result: MobileServiceHeroResult) {
        waiting = false
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private struct MountedServiceHeroHarness: View {
    @ObservedObject var model: MountedServiceHeroModel
    let audit: MountedServiceHeroAudit

    var body: some View {
        NavigationStack {
            MobileServiceHeroAuthorityGate(authority: model.authority, result: model.result) { result in
                if let item = result?.items.first {
                    NavigationLink {
                        Text(item.title)
                    } label: {
                        Text(item.title)
                    }
                    .accessibilityValue(item.title)
                    .onAppear {
                        audit.visibleTitle = item.title
                        audit.accessibilityTitle = item.title
                        audit.linkTitle = item.title
                        audit.loading = false
                    }
                    .onDisappear {
                        if audit.visibleTitle == item.title {
                            audit.visibleTitle = nil
                            audit.accessibilityTitle = nil
                            audit.linkTitle = nil
                        }
                    }
                    .task {
                        audit.warmStarts.append(item.title)
                        do {
                            try await Task.sleep(for: .seconds(30))
                        } catch {
                            audit.warmCancellations.append(item.title)
                        }
                    }
                } else {
                    ProgressView("Loading featured titles")
                        .onAppear { audit.loading = true }
                        .onDisappear { audit.loading = false }
                }
            }
        }
    }
}

private func serviceHeroItem(_ id: Int, title: String, type: MediaType) -> MediaItem {
    MediaItem(
        identifier: MediaIdentifier(id, type), title: title, overview: "",
        posterPath: "/\(id).jpg", backdropPath: "/\(id)-wide.jpg", voteAverage: 7, releaseDate: nil
    )
}
