import DenKit
import Foundation

/// Process-wide app configuration derived from launch arguments (TESTING §1, §13).
///
/// `--uitesting` swaps in mock services + fixture data and disables animations so
/// XCUITests are deterministic and offline. Deep links (`--deeplink den://…`) let a
/// test jump straight to a state without focus-walking the whole UI.
struct AppEnvironment {
    /// Lets XCUITests drive the empty/error states deterministically.
    enum MockMode: String {
        case normal, empty, error
        case personMissingKey = "person-missing-key"
        case pagingError = "paging-error"
    }
    enum StudioMockMode: String {
        case failOnce = "fail-once", lookupFailOnce = "lookup-fail-once"
        case lookupSlowRecovery = "lookup-slow-recovery"
        case lookupEmpty = "lookup-empty", empty
    }

    let isUITesting: Bool
    let startupDeepLink: URL?
    let mockMode: MockMode
    let studioMockMode: StudioMockMode?
    /// UI tests: a den-atlas that keeps reviewed rows for a Kid profile's Home.
    let mocksKidsHome: Bool
    /// Forces the (production-default) empty Sources provider, to test that an empty
    /// Sources screen still navigates back instead of letting focus escape to the tabs.
    let emptySources: Bool
    /// UI tests: make every mock source report as not-yet-cached, so the readiness surfaces (the
    /// "downloads first" chip, the all-uncached banner) can be exercised without a debrid.
    let uncachedSources: Bool
    /// UI tests: make every mock source one nothing can deliver (`unavailable`, no action), so the Play button's
    /// "Not available to play right now" state can be exercised.
    let undeliverableSources: Bool
    /// UI fixture for a source-presentation producer that requires a newer Den client.
    let sourceUpdateRequired: Bool
    /// UI tests that exercise sticky profile state opt into clearing only that profile namespace on first launch.
    let resetsProfiles: Bool
    /// Debug-only seed for reviewing the three-card profile UX before synced Kid libraries are activated.
    let previewsKidProfile: Bool
    /// UI-test-only canonical profile-directory seed. Unlike `previewsKidProfile`, this crosses the same validated
    /// directory boundary as a linked household, so tests may use it as evidence for household administration UI.
    let seedsPersistentKidProfile: Bool
    /// UI-test-only selection seed. Written through the production selection store after `--reset-profiles`, so
    /// role-aware journeys start from a deterministically restored Kid rather than racing focus-driven setup.
    let seedsActiveKidProfile: Bool
    /// UI-test-only: the preview Kid has watched this sitting's episodes (`EpisodeLimit`).
    let seedsReachedEpisodeLimit: Bool
    /// `--render-benchmark` (`make perf-ui`): keep the animations the other UI tests switch off, and time how each
    /// screen draws, writing its `perf: screen` line to the system log for the benchmark to read back.
    let isRenderBenchmark: Bool

    /// Any test run: a UI-test launch, or the app hosting the unit tests (which launches it with no
    /// arguments). Never syncs, and never reaches the production den-edge.
    let isTestRun: Bool

    static let current = AppEnvironment(arguments: ProcessInfo.processInfo.arguments,
                                        environment: ProcessInfo.processInfo.environment)

    init(arguments: [String], environment: [String: String] = [:]) {
        isUITesting = arguments.contains("--uitesting")
        isTestRun = TestRunEdgeGuard.isTestRun(arguments: arguments, environment: environment)
        mocksKidsHome = arguments.contains("--mock-kids-home")
        emptySources = arguments.contains("--empty-sources")
        uncachedSources = arguments.contains("--uncached-sources")
        undeliverableSources = arguments.contains("--undeliverable-sources")
        sourceUpdateRequired = arguments.contains("--source-update-required")
        resetsProfiles = arguments.contains("--reset-profiles")
        isRenderBenchmark = isUITesting && arguments.contains("--render-benchmark")
#if DEBUG
        previewsKidProfile = arguments.contains("--preview-kid")
        seedsPersistentKidProfile = isUITesting && arguments.contains("--persistent-kid")
        seedsActiveKidProfile = isUITesting && arguments.contains("--active-kid")
        seedsReachedEpisodeLimit = isUITesting && arguments.contains("--episode-limit-reached")
#else
        previewsKidProfile = false
        seedsPersistentKidProfile = false
        seedsActiveKidProfile = false
        seedsReachedEpisodeLimit = false
#endif
        if let i = arguments.firstIndex(of: "--deeplink"), i + 1 < arguments.count {
            startupDeepLink = URL(string: arguments[i + 1])
        } else {
            startupDeepLink = nil
        }
        if let i = arguments.firstIndex(of: "--mock-mode"), i + 1 < arguments.count,
           let mode = MockMode(rawValue: arguments[i + 1]) {
            mockMode = mode
        } else {
            mockMode = .normal
        }
        if let i = arguments.firstIndex(of: "--mock-studio-mode"), i + 1 < arguments.count {
            studioMockMode = StudioMockMode(rawValue: arguments[i + 1])
        } else {
            studioMockMode = nil
        }
    }

    /// Animations off under UI testing → focus settles predictably.
    var animationsDisabled: Bool { isUITesting && !isRenderBenchmark }

    /// The isolated defaults suite every hosted test runs against, or `.standard` in production.
    ///
    /// `@AppStorage` writes to `.standard`, so a test that flips a toggle (the den-edge custom-server
    /// switch, the OLED switch) left it flipped for the NEXT launch — the test then failed its own
    /// "off by default" precondition, passing or failing depending on what ran before it. Redirecting the
    /// default store makes every `@AppStorage` in the app per-suite, and keeps tests out of the real app's
    /// settings on a shared simulator.
    var defaultsSuite: UserDefaults {
        guard isTestRun else { return .standard }
        let isolated = UserDefaults(suiteName: Self.uiTestSuiteName)
        precondition(isolated != nil, "hosted tests require an isolated defaults suite")
        return isolated!
    }

    static let uiTestSuiteName = "fi.oxy.den.uitest"

    /// Hosting the unit tests: delete the preferences files earlier test runs left in this app's container. Tests
    /// open throwaway suites (`UserDefaults(suiteName: "<name>-\(UUID())")`) and nothing removes them, so a
    /// long-lived simulator had collected 36,000 of them, and every launch and termination of the app there took
    /// ~10 s longer. Den's own domains (`fi.oxy.den…`, profiles included) and the system's are kept.
    static func removeLeftoverTestSuites() {
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        let preferences = library.appendingPathComponent("Preferences", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: preferences.path) else { return }
        for name in names where name.hasSuffix(".plist")
            && !name.hasPrefix("fi.oxy.den") && !name.hasPrefix("com.apple") && !name.hasPrefix(".") {
            try? FileManager.default.removeItem(at: preferences.appendingPathComponent(name))
        }
    }
}
