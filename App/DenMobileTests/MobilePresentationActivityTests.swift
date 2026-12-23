@testable import Den
import Foundation
import DenKit
import DenLibraryClient
import Observation
import SwiftUI
import Testing
import UIKit

final class PresentationActivityBundleToken {}

@MainActor
final class HeldMobileMediaSelectionBoundary {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var waiting = false
    private var holds = true

    func wait() async {
        guard holds else { return }
        waiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        holds = false
        waiting = false
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
final class HeldMobileTrailerAnswer {
    private var continuation: CheckedContinuation<ResolvedTrailer, Never>?
    var holds = true
    private let answer: ResolvedTrailer

    init(answer: ResolvedTrailer) { self.answer = answer }

    func resolve() async -> ResolvedTrailer {
        guard holds else { return answer }
        return await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        holds = false
        continuation?.resume(returning: answer)
        continuation = nil
    }
}

@MainActor
@Observable
final class MobilePeriodicPlaybackHarness {
    var active = true
}

actor HeldPresentationSourceResolver: MobilePlaybackSourceResolving {
    private var continuation: CheckedContinuation<MobilePlaybackSourceResolution, Never>?
    private var requested = false

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        requested = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilRequested() async {
        while !requested { await Task.yield() }
    }

    func release(_ result: MobilePlaybackSourceResolution) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

struct MobileDetailPlaybackLifecycleFixture: View {
    let coordinator: MobileNativePlaybackCoordinator
    let harness: MobilePeriodicPlaybackHarness

    var body: some View {
        @Bindable var harness = harness
        Color.clear
            .modifier(MobileDetailNativePlaybackLifecycle(
                coordinator: coordinator,
                activity: harness.active ? .active : MobilePresentationActivity(
                    destinationSelected: false, routeVisible: true,
                    sceneActive: true, playerCovered: false
                )
            ))
    }
}

struct MobilePeriodicPlaybackFixture: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    let library: LibraryModel
    let item: MediaItem
    let remote: PairedLibrarySession.RemotePlayback
    let harness: MobilePeriodicPlaybackHarness

    var body: some View {
        @Bindable var harness = harness
        NavigationStack {
            VStack {
                MobileRemotePlaybackWidget(
                    state: state, session: session, library: library, playback: remote
                )
                MobilePosterCard(
                    state: state, library: library, item: item, allowsDiscovery: true,
                    context: MobileContentContext(state: state, library: library),
                    remotePlayback: remote, width: 150
                )
            }
        }
        .environment(\.mobilePresentationActivity, harness.active ? .active : Self.inactive)
    }

    private static let inactive = MobilePresentationActivity(
        destinationSelected: false, routeVisible: true, sceneActive: true, playerCovered: false
    )
}

@MainActor
@Observable
final class MobilePresentationShellHarness {
    var scenePhase = ScenePhase.active
    var browseRetryRevision = 0
}

struct MobilePresentationShellHarnessView: View {
    let state: MobileAppState
    let library: LibraryModel
    let router: MobileRouter
    let harness: MobilePresentationShellHarness

    var body: some View {
        MobileShell(state: state, library: library, router: router)
            .environment(\.scenePhase, harness.scenePhase)
            .environment(\.mobileBrowseRetryTestRevision, harness.browseRetryRevision)
    }
}

@MainActor
private final class MobilePresentationCoverBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    private(set) var state = MobilePlaybackState.idle
    let audioTracks: [MediaTrack] = []
    let subtitleTracks: [MediaTrack] = []

    func progress() -> AsyncStream<MobilePlaybackProgress> { AsyncStream { _ in } }
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        state = .loading
        return true
    }
    func play() { state = .playing }
    func pause() { if state != .idle { state = .paused } }
    func stop() { state = .idle }
    func seek(to time: TimeInterval) async {}
    func selectTrack(_ track: MediaTrack) {}
}

@Suite("Mobile retained presentation activity", .serialized)
@MainActor
struct MobilePresentationActivityTests {
    func waitUntil(
        timeout: Duration = .seconds(2), _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    func coverSession(
        state: MobileAppState, library: LibraryModel, item: MediaItem
    ) -> MobileNativePlayerSession {
        let source = MobilePlaybackSource(id: "presentation-cover", label: "Presentation cover")
        let candidate = StreamCandidate(
            id: source.id, origin: .addon, url: URL(string: "https://example.invalid/cover.mp4")!,
            title: source.label, container: .mp4
        )
        let seam = MobilePresentationCoverBackend()
        let backend = MobilePlaybackBackend(implementation: seam, replacementFactory: { _ in seam })
        return MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: source, candidate: candidate), item: item, episode: nil, startAt: 0,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: PairedPlaybackPreferences(), backend: backend
        )
    }

    @Test("selected route, foreground, and uncovered player jointly own presentation work")
    func combinedActivityContract() {
        func activity(
            selected: Bool = true, routeVisible: Bool = true,
            sceneActive: Bool = true, playerCovered: Bool = false
        ) -> MobilePresentationActivity {
            MobilePresentationActivity(
                destinationSelected: selected, routeVisible: routeVisible,
                sceneActive: sceneActive, playerCovered: playerCovered
            )
        }

        #expect(activity().allowsWork)
        #expect(!activity(selected: false).allowsWork, "retained Movies must stop when Series is selected")
        #expect(!activity(routeVisible: false).allowsWork, "a pushed detail must retire its retained root")
        #expect(!activity(sceneActive: false).allowsWork, "background scenes own no presentation work")
        #expect(!activity(playerCovered: true).allowsWork, "the native player covers every retained route")

        let router = MobileRouter()
        router.compactSelection = .movies
        let scroll = CGPoint(x: 0, y: 612.5)
        router.rememberSettledScrollOffset(scroll, for: "browse:movies:vertical")
        #expect(activity(selected: router.compactSelection == .movies).allowsWork)
        #expect(!activity(selected: router.compactSelection == .series).allowsWork)

        router.compactSelection = .series
        #expect(!activity(selected: router.compactSelection == .movies).allowsWork)
        #expect(activity(selected: router.compactSelection == .series).allowsWork)
        router.compactSelection = .settings
        router.compactSelection = .movies
        #expect(router.settledScrollOffset(for: "browse:movies:vertical") == scroll,
                "activity changes must not rebuild retained navigation or discard scroll")
    }

    @Test("held results cannot publish after route retirement")
    func latePublicationFence() throws {
        var fence = MobilePresentationPublicationFence()
        let active = MobilePresentationActivity.active
        let hidden = MobilePresentationActivity(
            destinationSelected: false, routeVisible: true, sceneActive: true, playerCovered: false
        )
        let firstValue = fence.begin(active)
        let first = try #require(firstValue)
        fence.invalidate()
        #expect(!fence.accepts(first, activity: active, cancelled: false))
        #expect(fence.begin(hidden) == nil)

        let latestValue = fence.begin(active)
        let latest = try #require(latestValue)
        #expect(fence.accepts(latest, activity: active, cancelled: false))
        #expect(!fence.accepts(latest, activity: hidden, cancelled: false))
        #expect(!fence.accepts(latest, activity: active, cancelled: true))
    }

    @Test("hidden revisions coalesce into one newest refresh on return")
    func derivedRefreshCoalescing() {
        let gate = MobilePresentationRefreshGate()
        let active = MobilePresentationActivity.active
        let hidden = MobilePresentationActivity(
            destinationSelected: true, routeVisible: true, sceneActive: true, playerCovered: true
        )

        #expect(gate.admit(lane: "movies", key: 1, activity: active))
        gate.complete(lane: "movies", key: 1)
        #expect(!gate.admit(lane: "movies", key: 1, activity: hidden))
        #expect(!gate.admit(lane: "movies", key: 2, activity: hidden))
        #expect(!gate.admit(lane: "movies", key: 3, activity: hidden))
        #expect(gate.admit(lane: "movies", key: 3, activity: active))
        #expect(!gate.admit(lane: "movies", key: 3, activity: active))
        gate.complete(lane: "movies", key: 3)
        #expect(!gate.admit(lane: "movies", key: 3, activity: hidden))
        #expect(!gate.admit(lane: "movies", key: 3, activity: active),
                "a tab round trip without a new revision must not rebuild")
        #expect(gate.admit(lane: "movies", key: 4, activity: active))
        gate.complete(lane: "movies", key: 4)
        #expect(!gate.admit(lane: "series", key: 9, activity: hidden))
        #expect(gate.admit(lane: "series", key: 9, activity: active))

        #expect(gate.admit(lane: "abandoned", key: 10, activity: active))
        gate.abandon(lane: "abandoned", key: 10)
        #expect(gate.admit(lane: "abandoned", key: 10, activity: active))
        #expect(!gate.admit(lane: "abandoned", key: 10, activity: active))
        gate.complete(lane: "abandoned", key: 10)

        #expect(gate.admit(lane: "held", key: 5, activity: active))
        #expect(!gate.admit(lane: "held", key: 5, activity: hidden))
        #expect(gate.admit(lane: "held", key: 5, activity: active),
                "an interrupted same-key build must recover once")
        #expect(!gate.admit(lane: "held", key: 5, activity: active))
    }

    @Test("interrupted requests retry once while completed requests stay quiet")
    func requestRecoveryCoalescing() {
        let gate = MobilePresentationRequestGate()
        let active = MobilePresentationActivity.active
        let hidden = MobilePresentationActivity(
            destinationSelected: false, routeVisible: true, sceneActive: true, playerCovered: false
        )

        #expect(gate.admit(lane: "search", key: 1, activity: active))
        #expect(!gate.admit(lane: "search", key: 1, activity: hidden))
        #expect(gate.admit(lane: "search", key: 1, activity: active))
        #expect(!gate.admit(lane: "search", key: 1, activity: active))
        gate.complete(lane: "search", key: 1)
        #expect(!gate.admit(lane: "search", key: 1, activity: hidden))
        #expect(!gate.admit(lane: "search", key: 1, activity: active))

        #expect(!gate.admit(lane: "search", key: 2, activity: hidden))
        #expect(!gate.admit(lane: "search", key: 3, activity: hidden))
        #expect(gate.admit(lane: "search", key: 3, activity: active))
        #expect(!gate.admit(lane: "search", key: 3, activity: active))

        #expect(gate.admit(lane: "person", key: 4, activity: active))
        gate.abandon(lane: "person", key: 4)
        #expect(gate.admit(lane: "person", key: 4, activity: active))
        gate.complete(lane: "person", key: 4)
        #expect(!gate.admit(lane: "person", key: 4, activity: active))
    }

    @Test("Home completed lanes stay quiet and the episode cadence survives suspension")
    func homeRequestAndMonitorCadence() {
        let gate = MobilePresentationRequestGate()
        let active = MobilePresentationActivity.active
        let hidden = MobilePresentationActivity(
            destinationSelected: true, routeVisible: true, sceneActive: true, playerCovered: true
        )
        for lane in ["home-load", "home-atlas", "home-services", "home-deep"] {
            #expect(gate.admit(lane: lane, key: "same", activity: active))
            gate.complete(lane: lane, key: "same")
            gate.suspend(lane: lane, key: "same")
            #expect(!gate.admit(lane: lane, key: "same", activity: hidden))
            #expect(!gate.admit(lane: lane, key: "same", activity: active))
        }
        #expect(gate.admit(lane: "home-atlas", key: "interrupted", activity: active))
        gate.suspend(lane: "home-atlas", key: "interrupted")
        #expect(gate.admit(lane: "home-atlas", key: "interrupted", activity: active))

        let completedAt = Date(timeIntervalSince1970: 519)
        var cadence = MobileNewEpisodeMonitorCadence(interval: 300)
        #expect(cadence.delay(until: completedAt) == nil)
        cadence.didComplete(at: completedAt)
        #expect(cadence.delay(until: completedAt.addingTimeInterval(2)) == 298)
        #expect(cadence.delay(until: completedAt.addingTimeInterval(300)) == 0)
    }

    @Test("mounted remote widget and poster badge stop periodic ticks while retained inactive")
    func retainedRemotePlaybackTimersStopAndResume() async throws {
        let fixture = try await MobileCommandFixture.open(kidTitle: true)
        defer { fixture.close() }
        let state = fixture.state
        let session = try #require(state.pairedLibrarySession)
        let library = try #require(session.library)
        let item = MediaItem(
            identifier: MediaIdentifier(519_880, .movie), title: "Remote timer", overview: "",
            posterPath: "/remote-timer.jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil
        )
        let remote = PairedLibrarySession.RemotePlayback(
            testingTarget: LibraryDeviceDirectory.Device(
                id: "timer-tv", name: "Timer TV", kind: "apple-tv", seen: Date(), controlVersion: 2
            ),
            identifier: item.identifier, title: item.title
        )
        let harness = MobilePeriodicPlaybackHarness()
        var events: [MobilePresentationWorkAudit.Event] = []
        MobilePresentationWorkAudit.observer = { events.append($0) }
        defer { MobilePresentationWorkAudit.observer = nil }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobilePeriodicPlaybackFixture(
            state: state, session: session, library: library, item: item, remote: remote, harness: harness
        ))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        #expect(await waitUntil(timeout: .seconds(2)) {
            events.filter { $0.operation == .tick && $0.surface == "remote-playback" }.count >= 2
                && events.filter { $0.operation == .tick && $0.surface == "poster-playback" }.count >= 2
        })
        harness.active = false
        try await Task.sleep(for: .milliseconds(350))
        let frozenTicks = events.filter { $0.operation == .tick }.count
        try await Task.sleep(for: .milliseconds(500))
        #expect(events.filter { $0.operation == .tick }.count == frozenTicks,
                "opacity-retained remote widgets and duplicate poster badges must remain frozen")

        harness.active = true
        #expect(await waitUntil {
            events.filter { $0.operation == .tick }.count > frozenTicks
        })
    }

    @Test("mounted Detail route retirement rejects a held automatic source answer")
    func mountedDetailRetirementCancelsNativePlayback() async throws {
        let resolver = HeldPresentationSourceResolver()
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let item = MediaItem(
            identifier: MediaIdentifier(519_881, .movie), title: "Held native play", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let coordinator = state.nativePlayback
        let harness = MobilePeriodicPlaybackHarness()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileDetailPlaybackLifecycleFixture(
            coordinator: coordinator, harness: harness
        ))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let resolving = Task {
            await coordinator.begin(
                item: item, episode: nil, runtimeMinutes: 90, state: state,
                library: library, context: MobileContentContext(state: state, library: library),
                automaticallyChoose: true
            )
        }
        await resolver.waitUntilRequested()
        harness.active = false
        #expect(await waitUntil { coordinator.phase == .idle })
        await resolver.release(.sources([
            MobilePlaybackSource(id: "late-mounted-source", label: "Late mounted source")
        ]))
        await resolving.value
        #expect(coordinator.phase == .idle)
        #expect(coordinator.player == nil)
        #expect(coordinator.choices.isEmpty)
    }

}
