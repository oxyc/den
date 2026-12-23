@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing
import UIKit

@MainActor
@Suite("Mobile subtitle timing")
struct MobileSubtitleTimingTests {
    @Test("touch controls are modal, localized, bounded and announce their value")
    func touchControlsAdjustClampAndDismiss() throws {
        let english = Locale(identifier: "en_US")
        let changedOffset = OffsetRecorder()
        var done = false
        var notifications: [(UIAccessibility.Notification, Any?)] = []
        let controller = MobileSubtitleTimingViewController(
            offset: 0,
            locale: english,
            onChange: {
                changedOffset.value = $0
                return changedOffset.value
            },
            onDone: { done = true },
            voiceOverRunning: { true },
            postAccessibility: { notifications.append(($0, $1)) }
        )

        controller.loadViewIfNeeded()
        controller.viewDidAppear(false)
        let buttons = buttons(in: controller.view)
        let earlier = try #require(buttons.first {
            $0.configuration?.title == "Earlier"
        })
        let later = try #require(buttons.first {
            $0.configuration?.title == "Later"
        })
        let doneButton = try #require(buttons.first {
            $0.configuration?.title == "Done"
        })
        let value = try #require(labels(in: controller.view).first {
            $0.accessibilityLabel == "Subtitle timing"
        })
        #expect(value.text == "+0.0s")

        #expect(controller.view.accessibilityViewIsModal)
        #expect(!controller.view.isAccessibilityElement,
                "the modal must expose its value and controls instead of hiding them behind the container")
        #expect(notifications.first?.0 == .screenChanged)
        #expect((notifications.first?.1 as? UILabel) === value,
                "opening must move VoiceOver focus into the real timing editor")

        later.sendActions(for: .primaryActionTriggered)
        let localizedHalfSecond = String(format: "%+.1f seconds", locale: english, 0.5)
        #expect(changedOffset.value == 0.5)
        #expect(value.accessibilityValue == localizedHalfSecond)
        #expect(notifications.last?.0 == .announcement)
        #expect(notifications.last?.1 as? String == localizedHalfSecond)

        verifyBounds(controller: controller, earlier: earlier, later: later, changedOffset: changedOffset)

        doneButton.sendActions(for: .primaryActionTriggered)
        #expect(done)
        controller.viewDidDisappear(false)
        #expect(notifications.last?.0 == .screenChanged)
        #expect(notifications.last?.1 == nil,
                "closing must return VoiceOver focus to the presenting playback controls")
    }

    @Test("profile locale replaces visible copy and announcements while presented and after reopening")
    func profileLocaleReplacement() throws {
        let changedOffset = OffsetRecorder()
        var notifications: [(UIAccessibility.Notification, Any?)] = []
        let controller = MobileSubtitleTimingViewController(
            offset: 0,
            locale: Locale(identifier: "en_US"),
            onChange: {
                changedOffset.value = $0
                return changedOffset.value
            },
            onDone: {},
            voiceOverRunning: { true },
            postAccessibility: { notifications.append(($0, $1)) }
        )
        controller.loadViewIfNeeded()
        controller.viewDidAppear(false)

        #expect(buttonTitles(in: controller.view) == ["Earlier", "Later", "Done"])
        #expect(labels(in: controller.view).contains { $0.text == "0.5 second steps" })
        let value = try #require(labels(in: controller.view).first { $0.accessibilityLabel == "Subtitle timing" })
        #expect(value.text == "+0.0s")
        #expect(value.accessibilityValue == "+0.0 seconds")

        controller.setLocale(Locale(identifier: "es_ES"))
        #expect(buttonTitles(in: controller.view) == ["Anterior", "Más tarde", "Listo"])
        #expect(labels(in: controller.view).contains { $0.text == "Pasos de 0,5 segundos" })
        #expect(value.accessibilityLabel == "Sincronización de subtítulos")
        #expect(value.text == "+0,0s")
        #expect(value.accessibilityValue == "+0,0 segundos")
        try button(titled: "Más tarde", in: controller.view).sendActions(for: .primaryActionTriggered)
        #expect(notifications.last?.0 == .announcement)
        #expect(notifications.last?.1 as? String == "+0,5 segundos",
                "a locale replacement must not publish the previous profile's English value")

        controller.viewDidDisappear(false)
        controller.setLocale(Locale(identifier: "sv_SE"))
        controller.viewDidAppear(false)
        #expect(buttonTitles(in: controller.view) == ["Tidigare", "Senare", "Klart"])
        #expect(labels(in: controller.view).contains { $0.text == "Steg om 0,5 sekunder" })
        #expect(value.accessibilityLabel == "Undertextsynkronisering")
        #expect(value.text == "+0,5s")
        #expect(value.accessibilityValue == "+0,5 sekunder")
        #expect(notifications.last?.0 == .screenChanged)
        #expect((notifications.last?.1 as? UILabel)?.accessibilityLabel == "Undertextsynkronisering",
                "reopening must move focus to the value localized for the current profile")
    }

    @Test("between-sheet invalidation clears the captured production presentation")
    func betweenSheetInvalidation() async throws {
        let fixture = try await fixture()
        defer { fixture.session.stopWithoutSaving() }
        let firstTrack = try #require(fixture.session.subtitleTracks.first)
        let secondTrack = try #require(fixture.session.subtitleTracks.last)
        fixture.session.select(firstTrack)
        let presentation = try #require(MobileSubtitleTimingPresentation(
            session: fixture.session, ownsSession: { true }
        ))

        fixture.session.select(secondTrack)

        #expect(presentation.validated(ownsSession: { true }) == nil,
                "selection invalidation while the tracks sheet closes must prevent timing-sheet presentation")

        let candidate = try await replacementFixture()
        defer { candidate.session.stopWithoutSaving() }
        candidate.session.select(try #require(candidate.session.subtitleTracks.first))
        let candidatePresentation = try #require(MobileSubtitleTimingPresentation(
            session: candidate.session, ownsSession: { true }
        ))
        candidate.first.fail()
        try await waitUntil { candidate.second.state == .playing }
        #expect(candidatePresentation.validated(ownsSession: { true }) == nil,
                "candidate invalidation while the tracks sheet closes must prevent timing-sheet presentation")
    }

    @Test("leased timing setter rejects failed and retired sessions")
    func failedAndRetiredSessionRejectLease() async throws {
        let failed = try await fixture()
        let failedTrack = try #require(failed.session.subtitleTracks.first)
        failed.session.select(failedTrack)
        let failedLease = try #require(failed.session.subtitleTimingLease())
        failed.backend.fail()
        try await waitUntil {
            if case .failed = failed.session.phase { return true }
            return false
        }
        #expect(failed.session.setSubtitleTimingOffset(0.5, lease: failedLease) == nil,
                "failed playback has no live timing authority and must not return its old offset")
        failed.session.stopWithoutSaving()

        let retired = try await fixture()
        let retiredTrack = try #require(retired.session.subtitleTracks.first)
        retired.session.select(retiredTrack)
        let retiredLease = try #require(retired.session.subtitleTimingLease())
        _ = await retired.session.finish()
        #expect(retired.session.phase == .retired)
        #expect(retired.session.setSubtitleTimingOffset(0.5, lease: retiredLease) == nil,
                "retired playback has no live timing authority and must not return its old offset")
    }

    @Test("the real mobile session shifts embedded and external cues and Reset restores zero")
    func sessionBackedCueShiftAndReset() async throws {
        let embedded = try await fixture()
        defer { embedded.session.stopWithoutSaving() }
        embedded.session.select(try #require(embedded.session.subtitleTracks.first))
        let embeddedController = try controller(for: embedded.session)
        try laterButton(in: embeddedController).sendActions(for: .primaryActionTriggered)

        #expect(embedded.session.subtitleTimingOffset == 0.5)
        #expect(embedded.session.externalSubtitleText == "Embedded cue",
                "the production session must ask its embedded cue source at the adjusted playhead")
        embedded.session.resetSubtitleTiming()
        #expect(embedded.session.subtitleTimingOffset == 0)
        #expect(embedded.session.externalSubtitleText == nil)

        let external = try await fixture(external: true)
        defer { external.session.stopWithoutSaving() }
        external.session.selectExternalSubtitle(try #require(external.session.externalSubtitles.first))
        try await waitUntil { external.session.selectedExternalSubtitleID != nil }
        let externalController = try controller(for: external.session)
        try laterButton(in: externalController).sendActions(for: .primaryActionTriggered)

        #expect(external.session.subtitleTimingOffset == 0.5)
        #expect(external.session.externalSubtitleText == "External cue",
                "the same session-owned offset must shift parsed sidecar cues")
        external.session.resetSubtitleTiming()
        #expect(external.session.subtitleTimingOffset == 0)
        #expect(external.session.externalSubtitleText == nil)
    }

    @Test("captured timing controllers reject selection, candidate and player replacement")
    func staleControllerOwnership() async throws {
        let selection = try await fixture()
        defer { selection.session.stopWithoutSaving() }
        let firstTrack = try #require(selection.session.subtitleTracks.first)
        let secondTrack = try #require(selection.session.subtitleTracks.last)
        selection.session.select(firstTrack)
        var currentSessionID = selection.session.id
        var dismissals = 0
        let staleSelection = try controller(
            for: selection.session, ownsSession: { currentSessionID == selection.session.id },
            onDone: { dismissals += 1 }
        )
        selection.session.select(secondTrack)
        try laterButton(in: staleSelection).sendActions(for: .primaryActionTriggered)
        #expect(selection.session.subtitleTimingOffset == 0)
        #expect(dismissals == 1, "a selection-replaced controller must retire instead of tuning the new track")

        let livePlayerController = try controller(
            for: selection.session, ownsSession: { currentSessionID == selection.session.id },
            onDone: { dismissals += 1 }
        )
        let replacement = try await fixture()
        defer { replacement.session.stopWithoutSaving() }
        currentSessionID = replacement.session.id
        try laterButton(in: livePlayerController).sendActions(for: .primaryActionTriggered)
        #expect(selection.session.subtitleTimingOffset == 0)
        #expect(dismissals == 2, "session.id replacement must fence the controller before sheet dismissal settles")

        let candidate = try await replacementFixture()
        defer { candidate.session.stopWithoutSaving() }
        candidate.session.select(try #require(candidate.session.subtitleTracks.first))
        let staleCandidate = try controller(for: candidate.session, onDone: { dismissals += 1 })
        candidate.first.fail()
        try await waitUntil { candidate.second.state == .playing && candidate.session.subtitleTimingOffset == 0 }
        try laterButton(in: staleCandidate).sendActions(for: .primaryActionTriggered)
        #expect(candidate.session.subtitleTimingOffset == 0)
        #expect(dismissals == 3, "candidate replacement must invalidate the captured timing lease")
    }

    private func controller(
        for session: MobileNativePlayerSession,
        ownsSession: @escaping () -> Bool = { true },
        onDone: @escaping () -> Void = {}
    ) throws -> MobileSubtitleTimingViewController {
        let lease = try #require(session.subtitleTimingLease())
        let controller = MobileSubtitleTimingViewController(
            session: session, lease: lease, ownsSession: ownsSession,
            onDone: onDone, voiceOverRunning: { false }
        )
        controller.loadViewIfNeeded()
        return controller
    }

    private func laterButton(in controller: MobileSubtitleTimingViewController) throws -> UIButton {
        try #require(buttons(in: controller.view).first {
            $0.configuration?.title == String(localized: "Later")
        })
    }

    private func buttons(in view: UIView) -> [UIButton] {
        (view as? UIButton).map { [$0] } ?? view.subviews.flatMap(buttons(in:))
    }

    private func button(titled title: String, in view: UIView) throws -> UIButton {
        try #require(buttons(in: view).first { $0.configuration?.title == title })
    }

    private func buttonTitles(in view: UIView) -> [String] {
        buttons(in: view).compactMap(\.configuration?.title)
    }

    private final class OffsetRecorder {
        var value = 0.0
    }

    private func verifyBounds(
        controller: MobileSubtitleTimingViewController,
        earlier: UIButton,
        later: UIButton,
        changedOffset: OffsetRecorder
    ) {
        controller.setOffset(MobileSubtitleTimingViewController.limit)
        changedOffset.value = MobileSubtitleTimingViewController.limit
        later.sendActions(for: .primaryActionTriggered)
        #expect(changedOffset.value == MobileSubtitleTimingViewController.limit)
        earlier.sendActions(for: .primaryActionTriggered)
        #expect(changedOffset.value == MobileSubtitleTimingViewController.limit - MobileSubtitleTimingViewController.step)
        controller.setOffset(-MobileSubtitleTimingViewController.limit)
        changedOffset.value = -MobileSubtitleTimingViewController.limit
        earlier.sendActions(for: .primaryActionTriggered)
        #expect(changedOffset.value == -MobileSubtitleTimingViewController.limit)
        later.sendActions(for: .primaryActionTriggered)
        #expect(changedOffset.value == -MobileSubtitleTimingViewController.limit + MobileSubtitleTimingViewController.step)
    }

    private func labels(in view: UIView) -> [UILabel] {
        (view as? UILabel).map { [$0] } ?? view.subviews.flatMap(labels(in:))
    }

    private struct Fixture {
        let session: MobileNativePlayerSession
        let backend: TimingPlaybackBackend
    }

    private func fixture(external: Bool = false) async throws -> Fixture {
        let backend = TimingPlaybackBackend()
        let plan = playbackPlan(external: external)
        let session = try makeSession(
            plan: plan,
            backend: MobilePlaybackBackend(
                implementation: backend, replacementFactory: { _ in backend },
                subtitleTextProvider: { (9..<10).contains($0) ? "Embedded cue" : nil }
            )
        )
        try await waitUntil { backend.state == .playing && session.subtitleTracks.count == 2 }
        return Fixture(session: session, backend: backend)
    }

    private struct ReplacementFixture {
        let session: MobileNativePlayerSession
        let first: TimingPlaybackBackend
        let second: TimingPlaybackBackend
    }

    private func replacementFixture() async throws -> ReplacementFixture {
        let first = TimingPlaybackBackend()
        let second = TimingPlaybackBackend()
        let firstCandidate = stream("timing-first")
        let secondCandidate = stream("timing-second")
        let choice = MobilePlaybackSource(id: firstCandidate.id, label: "Timing release")
        let plan = MobilePlaybackPlan(
            choice: choice,
            candidates: [.init(stream: firstCandidate), .init(stream: secondCandidate)]
        )
        let session = try makeSession(
            plan: plan,
            backend: MobilePlaybackBackend(
                implementation: first,
                replacementFactory: { $0.id == firstCandidate.id ? first : second },
                subtitleTextProvider: { (9..<10).contains($0) ? "Embedded cue" : nil }
            )
        )
        try await waitUntil { first.state == .playing && session.subtitleTracks.count == 2 }
        return ReplacementFixture(session: session, first: first, second: second)
    }

    private func makeSession(plan: MobilePlaybackPlan, backend: MobilePlaybackBackend) throws
        -> MobileNativePlayerSession {
        let item = MediaItem(
            identifier: MediaIdentifier(Int.random(in: 810_000...819_999), .movie),
            title: "Timing fixture", overview: "", posterPath: nil, backdropPath: nil,
            voteAverage: 0, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            testingLibrarySeed: [LibraryRecord(
                id: item.identifier, status: .watchlist, addedAt: Date(), title: item.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        return MobileNativePlayerSession(
            plan: plan, item: item, episode: nil, startAt: 0,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: .init(), backend: backend,
            persistFinalReceipt: { _ in false }, persistProgressReceipt: { _ in false }
        )
    }

    private func playbackPlan(external: Bool) -> MobilePlaybackPlan {
        let candidate = stream("timing")
        let choice = MobilePlaybackSource(id: candidate.id, label: "Timing release")
        guard external else { return MobilePlaybackPlan(choice: choice, candidate: candidate) }
        let sidecar = MobileExternalSubtitle(id: "external-subtitle-0", language: "en", detail: "Timing")
        let subtitle = AddonSubtitle(
            id: "timing-sidecar", url: URL(string: "https://subtitles.test/timing.srt")!, language: "en"
        )
        return MobilePlaybackPlan(
            choice: choice, candidate: candidate, externalSubtitles: [sidecar],
            subtitleCapability: MobileSubtitleCapability(subtitles: [subtitle], http: TimingSubtitleHTTP())
        )
    }

    private func stream(_ id: String) -> StreamCandidate {
        StreamCandidate(
            id: id, origin: .addon, url: URL(string: "https://media.test/\(id).mp4")!,
            title: id, container: .mp4
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}

private actor TimingSubtitleHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = Data("1\n00:00:09,000 --> 00:00:10,000\nExternal cue".utf8)
        let response = HTTPURLResponse(
            url: try #require(request.url), statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/x-subrip"]
        )!
        return (body, response)
    }
}

@MainActor
private final class TimingPlaybackBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    private(set) var state = MobilePlaybackState.idle
    let audioTracks: [MediaTrack] = []
    let subtitleTracks = [
        MediaTrack(id: 7, kind: .subtitle, label: "English embedded", languageCode: "en"),
        MediaTrack(id: 8, kind: .subtitle, label: "Swedish embedded", languageCode: "sv"),
    ]
    private var progressContinuation: AsyncStream<MobilePlaybackProgress>.Continuation?

    func progress() -> AsyncStream<MobilePlaybackProgress> {
        AsyncStream { continuation in
            progressContinuation = continuation
            continuation.yield(.init(time: 10, duration: 2_400))
        }
    }

    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        state = .loading
        return true
    }

    func play() { state = .playing }
    func pause() { if state != .idle { state = .paused } }
    func stop() {
        state = .idle
        progressContinuation?.finish()
        progressContinuation = nil
    }
    func seek(to time: TimeInterval) async {}
    func selectTrack(_ track: MediaTrack) {}
    func fail() { state = .failed("replace timing candidate") }
}
