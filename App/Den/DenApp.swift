import AetherEngine
import DenKit
import SwiftUI
import UIKit

/// The Den tvOS app entry point.
///
/// M0-00/M0-01: a minimal but real SwiftUI-lifecycle app that links `DenKit`,
/// proving the app target, the package link, and the simulator/XCUITest loop.
/// Grows into the 5-tab shell in M0-04.
@main
struct DenApp: App {
    @Environment(\.scenePhase) private var scenePhase
    /// Abnormal-termination capture (CC-02) — installs handlers on launch.
    private let crashReporter = CrashReporter()

    /// Main-thread stalls into the device log, in a build that ships one, and into each screen's stall count.
    /// A probe every 50 ms: one empty main-queue block each, a third of the display link's own 60 a second. A stall
    /// is read up to one interval short, so a slower probe both missed most 50–100 ms stalls and under-read the rest.
    private static let watchdog = MainThreadWatchdog(threshold: .milliseconds(50), interval: .milliseconds(50)) { milliseconds in
        MainThreadWatchdog.log(milliseconds)
        PerformanceAudit.recordStall(milliseconds)
    }

    /// "Connect to your Den", asked before `RootView` builds the app's model, so a server chosen there is the one
    /// everything starts with. Nil when the build or the person already named a server, or the person went on
    /// without one.
    @State private var serverSetup: DenServerSetupModel?
    /// Where the shell opens once the person chose to add a source plugin instead of a server.
    @State private var openAfterSetup: URL?

    init() {
        if !AppEnvironment.current.isTestRun {
            Self.configureReports()
            crashReporter.reportPreviousFailure()
            PerformanceAudit.report(journey: .launch, stage: .appInit,
                                    durationMs: Perf.sinceProcessStart)
            _ = Self.watchdog
        }
        ScreenMetrics.foreground()
        if ScreenMetrics.measures, ScreenMetrics.logsVisits { FocusLatencyProbe.shared.start() }
        DenLog.shared.info(.perf, "launch: app init at \(Perf.sinceProcessStartText)")
        // Disable UIKit animations under --uitesting so transitions/focus settle instantly
        // (the flag existed but was never consumed) — meaningfully faster XCUITests.
        if AppEnvironment.current.animationsDisabled {
            UIView.setAnimationsEnabled(false)
        }
        if AppEnvironment.current.isUITesting {
            // Wipe the test suite each launch, before anything reads it. It persists on the simulator like
            // any other suite, so a toggle a test flips (custom server, OLED) stays flipped for the NEXT
            // launch and the next test fails its own "off by default" precondition — order-dependent
            // flakiness that looks like a timing bug.
            UserDefaults.standard.removePersistentDomain(forName: AppEnvironment.uiTestSuiteName)
        } else if AppEnvironment.current.isTestRun {
            AppEnvironment.removeLeftoverTestSuites()
        } else {
            // This is bounded to three Keychain deletes and marks completion only after all three succeed. Keep it
            // away from app initialization, first-frame work, and profile switching; failures retry next launch.
            Task.detached(priority: .utility) {
                RetiredOwnerSplitKeychainCleanup.runIfNeeded()
            }
        }
        DenImagePipeline.configure()   // CC-15 / V2-29
        // The playback engine's own diagnostics — session, demux, the loopback HLS server, ffmpeg warnings,
        // software decode — into DenLog, so they reach the device log collector interleaved with Den's
        // lines. Without this they stay in the device's unified log. Debug level: a normal install drops
        // them before any work is done; a build with a collector configured sees them. The engine has
        // already redacted credentials from each line, and DenLog redacts again.
        EngineLog.handler = { DenLog.shared.debug(.engine, $0) }
        // Keep the engine release in every diagnostic bundle. A stale installed SwiftPM checkout once made
        // a Dolby Vision report look as if it carried AE#532 while the running binary predated that fix.
        DenLog.shared.info(.engine, "AetherEngine \(AetherEngine.version)")
        // After the UI-test suite is wiped above: the choice is read from it.
        _serverSetup = State(initialValue: Self.serverSetupIfNeeded())
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let serverSetup {
                    ServerSetupView(model: serverSetup) { finishServerSetup($0) }
                } else {
                    RootView(openOnAppear: openAfterSetup)
                }
            }
            // Points every `@AppStorage` at the isolated suite under `--uitesting` (a no-op in
            // production). Without it a test that flips a toggle leaves it flipped for the next launch.
            .defaultAppStorage(AppEnvironment.current.defaultsSuite)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                FailureAudit.resume()
                crashReporter.enteredForeground()
                ScreenMetrics.foreground()
            case .background:
                crashReporter.enteredBackground()
                ScreenMetrics.background()
                PerformanceAudit.report(journey: .memory, stage: .background)
            // Covered (Siri, the control centre): nothing of ours is being drawn, so nothing to time.
            case .inactive: FrameHitchMonitor.shared.stop()
            @unknown default: break
            }
        }
    }

    /// Reports go to the household's den-edge; with none configured nothing is sent.
    private static func configureReports() {
        guard DenEdge.isConfigured() else { return }
        PerformanceAudit.configure(baseURL: DenEdge.baseURL(), platform: .appleTv)
        FailureAudit.configure(baseURL: DenEdge.baseURL(), platform: .appleTv)
    }

    private static func serverSetupIfNeeded() -> DenServerSetupModel? {
        let choice = DenServerChoice(defaults: AppEnvironment.current.defaultsSuite)
        guard choice.needsSetup(build: .current) else { return nil }
        // A test run reaches no server: every check fails as unreachable.
        let http: any HTTPClient = AppEnvironment.current.isTestRun ? TestRunHTTPClient() : URLSession.uncached
        return DenServerSetupModel(probe: DenServerProbe(http: http), choice: choice)
    }

    private func finishServerSetup(_ outcome: ServerSetupView.Outcome) {
        switch outcome {
        case .connected:
            if !AppEnvironment.current.isTestRun { Self.configureReports() }
        case .addPlugin:
            openAfterSetup = URL(string: "den://settings/plugins")
        case .withoutServer:
            break
        }
        serverSetup = nil
    }
}
