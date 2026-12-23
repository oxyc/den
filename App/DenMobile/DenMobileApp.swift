import AetherEngine
import DenKit
import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// Owns Mobile's app-lifetime watchdog and aggregate foreground frame sampling across every window. One scene
/// leaving the foreground cannot stop another active scene's display link or flush the visit it still owns.
@MainActor
final class MobilePerformanceLifecycle {
    static let shared = MobilePerformanceLifecycle(
        startWatchdog: {
            _ = MobilePerformanceLifecycle.watchdog
            if ScreenMetrics.measures, ScreenMetrics.logsVisits { TouchLatencyProbe.shared.start() }
        },
        foreground: ScreenMetrics.foreground,
        background: ScreenMetrics.background,
        inactive: { FrameHitchMonitor.shared.stop() }
    )

    /// A utility-priority probe every 50 ms, matching tvOS. A probe enqueues one main-queue block and never
    /// records raw viewer data; only a threshold-crossing duration enters the bounded performance ledger.
    private static let watchdog = MainThreadWatchdog(
        threshold: .milliseconds(50), interval: .milliseconds(50)
    ) { milliseconds in
        MainThreadWatchdog.log(milliseconds)
        PerformanceAudit.recordStall(milliseconds)
    }

    private let startWatchdog: @MainActor () -> Void
    private let foreground: @MainActor () -> Void
    private let background: @MainActor () -> Void
    private let inactive: @MainActor () -> Void
    private var started = false
    private var scenes: [UUID: ScenePhase] = [:]
    private(set) var aggregatePhase: ScenePhase?
    private var aggregateOwner: UUID?
    var hasActiveScene: Bool { scenes.values.contains(.active) }

    init(startWatchdog: @escaping @MainActor () -> Void, foreground: @escaping @MainActor () -> Void,
         background: @escaping @MainActor () -> Void, inactive: @escaping @MainActor () -> Void) {
        self.startWatchdog = startWatchdog
        self.foreground = foreground
        self.background = background
        self.inactive = inactive
    }

    func start() {
        guard !started else { return }
        started = true
        startWatchdog()
        _ = reconcileScenes()
    }

    @discardableResult
    func scenePhaseChanged(_ scene: UUID, to next: ScenePhase) -> Bool {
        guard scenes[scene] != next else { return false }
        scenes[scene] = next
        return reconcileScenes(preferredOwner: scene)
    }

    @discardableResult
    func removeScene(_ scene: UUID) -> Bool {
        guard scenes.removeValue(forKey: scene) != nil else { return false }
        return reconcileScenes()
    }

    /// A root task may finish long after its initial scene callback. Only the root that still owns the aggregate
    /// phase may replay that state into the shared model; a background root and a removed root have no authority.
    func startupPresentationActive(for scene: UUID) -> Bool? {
        guard aggregateOwner == scene, scenes[scene] != nil, let aggregatePhase else { return nil }
        return aggregatePhase == .active
    }

    private func reconcileScenes(preferredOwner: UUID? = nil) -> Bool {
        guard started else { return false }
        let next = nextAggregatePhase()
        reconcileOwner(for: next, preferred: preferredOwner)
        guard next != aggregatePhase else { return false }
        aggregatePhase = next
        guard let next else { return true }
        switch next {
        case .active: foreground()
        case .background: background()
        // Covered by Control Center or a call banner: stop callbacks without ending/flushing the visit.
        case .inactive: inactive()
        @unknown default: inactive()
        }
        return true
    }

    private func nextAggregatePhase() -> ScenePhase? {
        if scenes.values.contains(.active) {
            return .active
        }
        if scenes.values.contains(.inactive) { return .inactive }
        if !scenes.isEmpty { return .background }
        // Closing the final window ends its visible visit. Do not sample again until a real scene is active.
        return aggregatePhase == nil || aggregatePhase == .background ? nil : .background
    }

    private func reconcileOwner(for phase: ScenePhase?, preferred: UUID?) {
        guard let phase else {
            aggregateOwner = nil
            return
        }
        let ownerStillMatches = aggregateOwner.flatMap { scenes[$0] } == phase
        guard !ownerStillMatches else { return }
        if let preferred, scenes[preferred] == phase {
            aggregateOwner = preferred
        } else {
            aggregateOwner = scenes.first { $0.value == phase }?.key
        }
    }
}

@MainActor
final class MobileApplicationDelegate: NSObject, UIApplicationDelegate {
    private let notificationTaps = MobileNotificationTapHandler()

    func application(
        _: UIApplication,
        didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Set before launch finishes, or a tap that cold-starts Den is dropped.
        UNUserNotificationCenter.current().delegate = notificationTaps
        return true
    }

    func application(
        _: UIApplication,
        configurationForConnecting session: UISceneSession,
        options _: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication {
            configuration.delegateClass = MobileWindowSceneDelegate.self
        }
        return configuration
    }
}

@MainActor
final class MobileWindowSceneDelegate: NSObject, UIWindowSceneDelegate {
    @available(iOS, introduced: 13.0, deprecated: 26.0)
    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdate previousCoordinateSpace: any UICoordinateSpace,
        interfaceOrientation previousInterfaceOrientation: UIInterfaceOrientation,
        traitCollection previousTraitCollection: UITraitCollection
    ) {
        MobileScreenMirrorSceneUpdates.deliver(windowScene)
    }

    @available(iOS 26.0, *)
    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdateEffectiveGeometry _: UIWindowScene.Geometry
    ) {
        // UIKit documents this callback as always arriving when an existing scene moves between screens.
        MobileScreenMirrorSceneUpdates.deliver(windowScene)
    }
}

@main
struct DenMobileApp: App {
    @UIApplicationDelegateAdaptor(MobileApplicationDelegate.self) private var applicationDelegate
    // Building the encrypted library/session graph can touch disk. Keep it out of App construction so SwiftUI
    // can commit Den's dark Home-shaped launch surface before that work begins instead of exposing UIKit's white
    // window for the whole cold-start interval.
    @State private var state: MobileAppState?
    private let isTestRun: Bool
    init() {
        isTestRun = TestRunEdgeGuard.isTestRun(arguments: ProcessInfo.processInfo.arguments,
                                               environment: ProcessInfo.processInfo.environment)
        DenImagePipeline.configure()
        // The playback engine's own diagnostics into DenLog, as on tvOS (`DenApp`). Its AirPlay decisions (the loopback
        // served on the LAN address, a receiver that never started, sound-only on the software path) are logged only
        // there; without this an iPhone/iPad device log said nothing of an AirPlay attempt at all.
        EngineLog.handler = { DenLog.shared.debug(.engine, $0) }
        DenLog.shared.info(.engine, "AetherEngine \(AetherEngine.version)")
        // MobileShell supplies Den's own labelled glass navigation. iOS 26 can resurrect the native
        // TabView focus/selection pill even when SwiftUI's tab-bar toolbar is hidden, leaving a second bar
        // underneath ours. Suppress the backing UIKit bar before any scene constructs its TabView.
        UITabBar.appearance().isHidden = true
        // Install App Intent handlers without constructing the library graph; `state` remains lazy so cold launch
        // still paints Home before touching protected storage.
        _ = MobileAppRuntime.shared
        guard !isTestRun else { return }
        let crashMarker = StructuredCrashMarker(
            markerURL: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("den-crash-marker.txt")
        )
        MobileAppState.configureReports()
        if crashMarker.previous != nil {
            FailureAudit.report(operation: .uncaught, kind: .uncaught, errorClass: .unknown,
                                module: .app, uncaught: true)
        }
        PerformanceAudit.report(journey: .launch, stage: .appInit, durationMs: Perf.sinceProcessStart)
        MobilePerformanceLifecycle.shared.start()
    }

    var body: some Scene {
        WindowGroup {
#if DEBUG
            if let coordinator = MobileCrossHostQualification.requested() {
                MobileCrossHostQualificationRoot(coordinator: coordinator)
            } else if let fixture = MobileServiceHeroLoadingSmokeFixture.requested() {
                MobileServiceHeroLoadingSmokeRoot(fixture: fixture)
            } else if let fixture = MobilePlaybackRecoverySmokeFixture.requested() {
                MobilePlaybackRecoverySmokeRoot(fixture: fixture)
            } else if MobileRecoverySmokeFixture.requested() {
                MobileRecoverySmokeRoot()
            } else if let layout = MobileProductionSmokeFixture.requested() {
                MobileProductionSmokeRoot(layout: layout)
            } else if let fixture = MobileSmokeFixture.requested() {
                MobileSmokeFixtureRoot(fixture: fixture)
            } else if isTestRun {
                MobileHomeLaunchPlaceholder()
                    .preferredColorScheme(.dark)
                    .accessibilityIdentifier("mobile-hosted-test-root")
            } else {
                productionRoot
            }
#else
            if isTestRun {
                MobileHomeLaunchPlaceholder()
                    .preferredColorScheme(.dark)
                    .accessibilityIdentifier("mobile-hosted-test-root")
            } else {
                productionRoot
            }
#endif
        }
        .commands {
            MobileNavigationCommands()
        }
        // Looks for new episodes of followed series while Den is closed.
        .backgroundTask(.appRefresh(MobileNewEpisodeNotifications.taskID)) {
            await MobileNewEpisodeNotifications.backgroundRefresh()
        }
    }

    @ViewBuilder private var productionRoot: some View {
        if let state {
            MobileRootView(state: state)
        } else {
            MobileHomeLaunchPlaceholder()
                .preferredColorScheme(.dark)
                .background(MobileTheme.background.ignoresSafeArea())
                .task {
                    // Let the placeholder win the first render transaction before synchronous initializers run.
                    await Task.yield()
                    guard state == nil else { return }
                    state = MobileAppRuntime.shared.state
                }
        }
    }
}
