@testable import Den
import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import SwiftUI
import Testing

private actor MobileHomeFetchGate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilEntered() async {
        while !entered { await Task.yield() }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@Suite("Mobile performance telemetry lifecycle")
@MainActor
struct MobileTelemetryLifecycleTests {
    @Test("the mobile home check is keyed by the household session and remembers one terminal refusal")
    func routeProbeUpgradeRequired() async throws {
        let secure = InMemorySecureStore()
        let key = Data(repeating: 0x42, count: 32)
        let session = try #require(HouseholdSession(recoveredLibraryKey: key))
        #expect(HouseholdSessionStore(secure: secure).save(session))
        let transport = MobileRouteUpgradeHTTP()
        let check = MobileAppState.routeHomeCheck(secure: secure, transport: transport)
        let candidate = try #require(URL(string: "https://edge.invalid"))

        #expect(!(await check.holdsLibrary(candidate)))
        #expect(!(await check.holdsLibrary(candidate)))
        let libraryID = LibraryWire.Keys(libraryKey: .init(data: key)).id
        #expect(check.requirement(for: libraryID) != nil)
        #expect(await transport.count == 1)
    }

    @Test("the production update-required gate has selected-language recovery and accessibility copy")
    func updateRequiredPresentation() {
        let english = MobileLibraryUpdateRequiredPresentation(locale: Locale(identifier: "en"))
        let spanish = MobileLibraryUpdateRequiredPresentation(locale: Locale(identifier: "es"))
        let swedish = MobileLibraryUpdateRequiredPresentation(locale: Locale(identifier: "sv"))

        #expect(english.title == "Library update required")
        #expect(english.action == "Use the separate local-only library")
        #expect(english.announcement == "Library update required. "
            + "Install a newer build of Den on this device to keep using this library.")
        #expect(spanish.title == "Se requiere actualización de la biblioteca")
        #expect(spanish.action == "Utilice la biblioteca local independiente")
        #expect(spanish.actionHint == "Abre la biblioteca independiente de este dispositivo. "
            + "El hogar vinculado y sus cambios en cola permanecen sin cambios.")
        #expect(swedish.title == "Biblioteksuppdatering krävs")
        #expect(swedish.action == "Använd det separata lokala biblioteket")
        #expect(swedish.actionHint == "Öppnar enhetens separata bibliotek. "
            + "Det länkade hushållet och dess köade ändringar lämnas oförändrade.")
    }

    @Test("multiple scenes aggregate foreground ownership and clean up without duplicate links")
    func lifecycleOwnsWatchdogAndFramesAcrossScenes() {
        var actions: [String] = []
        let first = UUID()
        let second = UUID()
        let lifecycle = MobilePerformanceLifecycle(
            startWatchdog: { actions.append("watchdog") },
            foreground: { actions.append("foreground") },
            background: { actions.append("background") },
            inactive: { actions.append("inactive") }
        )

        lifecycle.start()
        lifecycle.start()
        #expect(actions == ["watchdog"])
        lifecycle.scenePhaseChanged(first, to: .active)
        lifecycle.scenePhaseChanged(second, to: .background)
        lifecycle.scenePhaseChanged(second, to: .inactive)
        lifecycle.scenePhaseChanged(second, to: .background)
        lifecycle.scenePhaseChanged(first, to: .inactive)
        lifecycle.scenePhaseChanged(first, to: .background)
        lifecycle.scenePhaseChanged(second, to: .active)
        lifecycle.scenePhaseChanged(second, to: .active)
        #expect(lifecycle.hasActiveScene)
        lifecycle.removeScene(second)
        #expect(!lifecycle.hasActiveScene)
        lifecycle.removeScene(first)
        lifecycle.removeScene(first)

        #expect(actions == ["watchdog", "foreground", "inactive", "background", "foreground", "background"])
    }

    @Test("background-first startup never begins frame sampling before an active scene")
    func backgroundFirstLifecycleDoesNotSample() {
        var actions: [String] = []
        let lifecycle = MobilePerformanceLifecycle(
            startWatchdog: { actions.append("watchdog") },
            foreground: { actions.append("foreground") },
            background: { actions.append("background") },
            inactive: { actions.append("inactive") }
        )
        let scene = UUID()

        lifecycle.start()
        lifecycle.scenePhaseChanged(scene, to: .background)
        lifecycle.scenePhaseChanged(scene, to: .inactive)

        #expect(actions == ["watchdog", "background", "inactive"])
    }

    @Test("production roots fence delayed startup writes and hand aggregate ownership between scenes")
    func productionRootInterleavingOwnsSharedPresentation() {
        var presentationWrites: [Bool] = []
        let first = UUID()
        let second = UUID()
        let lifecycle = MobilePerformanceLifecycle(
            startWatchdog: {}, foreground: {}, background: {}, inactive: {}
        )
        let firstRoot = MobileRootSceneWiring(
            lifecycle: lifecycle, setPresentationActive: { presentationWrites.append($0) }
        )
        let secondRoot = MobileRootSceneWiring(
            lifecycle: lifecycle, setPresentationActive: { presentationWrites.append($0) }
        )
        lifecycle.start()

        #expect(firstRoot.phaseChanged(first, to: .active) == .active)
        #expect(secondRoot.phaseChanged(second, to: .background) == nil)
        secondRoot.reconcileStartup(second)
        #expect(secondRoot.phaseChanged(second, to: .inactive) == nil)
        secondRoot.reconcileStartup(second)
        firstRoot.reconcileStartup(first)
        #expect(presentationWrites == [true, true])

        #expect(firstRoot.phaseChanged(first, to: .inactive) == .inactive)
        #expect(secondRoot.phaseChanged(second, to: .active) == .active)
        firstRoot.reconcileStartup(first)
        firstRoot.remove(first)
        secondRoot.reconcileStartup(second)
        #expect(presentationWrites == [true, true, false, true, true])

        secondRoot.remove(second)
        #expect(presentationWrites == [true, true, false, true, true, false])
    }

    @Test("fresh Home reports content and settled only after its final phase is published")
    func homeOwnsLaunchSettling() async {
        var reports: [(PerformanceAudit.Stage, String)] = []
        var model: MobileHomeModel!
        let telemetry = MobileLaunchTelemetry { stage in
            reports.append((stage, Self.phaseName(model.phase)))
        }
        model = MobileHomeModel(launchTelemetry: telemetry)
        let shelf = Self.shelf(1, title: "Fresh")

        await model.load(client: Self.client, allowsDiscovery: true, reportsLaunch: true, fetch: { [shelf] })
        await model.load(client: Self.client, allowsDiscovery: true, reportsLaunch: true, fetch: { [shelf] })

        #expect(reports.map(\.0) == [.content, .settled])
        #expect(reports.map(\.1) == ["loaded:Fresh", "loaded:Fresh"])
    }

    @Test("saved Home reports content first and the reconciled final state settles once")
    func savedHomeMilestonesAreAuthoritative() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = Self.shelf(2, title: "Saved")
        let fresh = Self.shelf(3, title: "Fresh")
        let store = SavedShelfStore(
            profile: "profile", policy: "policy", currentPolicy: { "policy" }, directory: directory
        )
        await store.save([saved], heroShelfID: nil)
        var reports: [(PerformanceAudit.Stage, String)] = []
        var model: MobileHomeModel!
        let telemetry = MobileLaunchTelemetry { stage in
            reports.append((stage, Self.phaseName(model.phase)))
        }
        model = MobileHomeModel(launchTelemetry: telemetry)

        await model.load(
            client: Self.client, allowsDiscovery: true, saved: store, reportsLaunch: true,
            fetch: { [fresh] }
        )

        #expect(reports.map(\.0) == [.content, .settled])
        #expect(reports.map(\.1) == ["loaded:Saved", "loaded:Fresh"])
    }

    @Test("restricted and failed Home settle without inventing content")
    func terminalEmptyStatesSettleWithoutContent() async {
        var restrictedReports: [PerformanceAudit.Stage] = []
        let restricted = MobileHomeModel(launchTelemetry: MobileLaunchTelemetry {
            restrictedReports.append($0)
        })
        await restricted.load(client: Self.client, allowsDiscovery: false, reportsLaunch: true)

        var failureReports: [PerformanceAudit.Stage] = []
        let failed = MobileHomeModel(launchTelemetry: MobileLaunchTelemetry {
            failureReports.append($0)
        })
        await failed.load(client: Self.client, allowsDiscovery: true, reportsLaunch: true, fetch: {
            throw URLError(.notConnectedToInternet)
        })

        #expect(restrictedReports == [.settled])
        #expect(failureReports == [.settled])
        #expect(Self.phaseName(restricted.phase) == "restricted")
        #expect(Self.phaseName(failed.phase) == "failed")
    }

    @Test("profile or library replacement suppresses the stale Home milestones")
    func replacementOwnsLaunchMilestones() async {
        let gate = MobileHomeFetchGate()
        var reports: [PerformanceAudit.Stage] = []
        let model = MobileHomeModel(launchTelemetry: MobileLaunchTelemetry { reports.append($0) })
        let staleShelf = Self.shelf(4, title: "Stale")
        let replacementShelf = Self.shelf(5, title: "Replacement")
        let stale = Task { @MainActor in
            await model.load(client: Self.client, allowsDiscovery: true, reportsLaunch: true, fetch: {
                await gate.hold()
                return [staleShelf]
            })
        }
        await gate.waitUntilEntered()

        await model.load(client: Self.client, allowsDiscovery: true, reportsLaunch: true, fetch: {
            [replacementShelf]
        })
        await gate.release()
        await stale.value

        #expect(reports == [.content, .settled])
        #expect(Self.phaseName(model.phase) == "loaded:Replacement")
    }

    @Test("a distinct profile model cannot publish after its actual authority was replaced")
    func distinctModelReplacementOwnsLaunchPayload() async {
        let gate = MobileHomeFetchGate()
        var staleIsCurrent = true
        var reports: [PerformanceAudit.Stage] = []
        let telemetry = MobileLaunchTelemetry { reports.append($0) }
        let stale = MobileHomeModel(launchTelemetry: telemetry)
        let replacement = MobileHomeModel(launchTelemetry: telemetry)
        let staleTask = Task { @MainActor in
            await stale.load(
                client: Self.client, allowsDiscovery: true, reportsLaunch: true,
                isCurrent: { staleIsCurrent },
                fetch: {
                    await gate.hold()
                    return [Self.shelf(6, title: "Retired")]
                }
            )
        }
        await gate.waitUntilEntered()
        staleIsCurrent = false

        await replacement.load(client: Self.client, allowsDiscovery: true, reportsLaunch: true, fetch: {
            [Self.shelf(7, title: "Current")]
        })
        await gate.release()
        await staleTask.value

        #expect(reports == [.content, .settled])
        #expect(Self.phaseName(stale.phase) == "loading")
        #expect(Self.phaseName(replacement.phase) == "loaded:Current")
    }

    @Test("non-Home terminal payload settles once and suppresses later Home launch content")
    func terminalPayloadSuppressesLaterHomeMilestones() {
        var payloads: [(PerformanceAudit.Stage, PerformanceAudit.Route)] = []
        let telemetry = MobileLaunchTelemetry(reportPayload: { payloads.append(($0, $1)) })

        telemetry.report(.settled, route: .other)
        telemetry.report(.content)
        telemetry.report(.settled, route: .home)

        #expect(payloads.map(\.0) == [.settled])
        #expect(payloads.map(\.1) == [.other])
    }

    @Test("production startup wiring distinguishes Home from every non-Home terminal gate")
    func productionLaunchDestinations() {
        let pending = MobileLaunchSnapshot(
            didStart: false, sessionState: .loading, isContinuingLocally: false, hasLibrary: false,
            hasStartupError: false, hasHouseholdOpenError: false, hasPairedSession: false,
            pairedStatus: nil, isSelectingProfile: false
        ).destination
        let pairing = Self.destination(session: .missing)
        let unavailable = Self.destination(session: .unavailable)
        let corrupt = Self.destination(session: .corrupt)
        let selecting = Self.destination(
            session: .available, paired: .profileSelectionRequired, isSelectingProfile: true
        )
        let pairedOpening = [
            Self.destination(session: .available, paired: .opening),
            Self.destination(session: .available, paired: .checkingHousehold),
            Self.destination(session: .available, paired: .syncingLegacyLibrary)
        ]
        let profile = Self.destination(session: .available, paired: .profileSelectionRequired)
        let householdFailures = [
            Self.destination(session: .available, paired: .invalidProfileDirectory),
            Self.destination(session: .available, paired: .unavailable),
            Self.destination(session: .available, paired: .updateRequired(minimum: nil)),
            Self.destination(session: .available, paired: .moved),
            Self.destination(session: .available, paired: .ready)
        ]
        let pairedHome = Self.destination(session: .available, paired: .ready, hasLibrary: true)
        let startupFailure = MobileLaunchSnapshot(
            didStart: true, sessionState: .missing, isContinuingLocally: true, hasLibrary: false,
            hasStartupError: true, hasHouseholdOpenError: false, hasPairedSession: false,
            pairedStatus: nil, isSelectingProfile: false
        ).destination
        let constructorFailure = Self.destination(session: .available, householdOpenError: true)

        #expect(pending == .pending)
        #expect(pairing == .pairing)
        #expect(unavailable == .recovery)
        #expect(corrupt == .recovery)
        #expect(selecting == .pending)
        #expect(pairedOpening.allSatisfy { $0 == .pending })
        #expect(profile == .profileSelection)
        #expect(householdFailures.allSatisfy { $0 == .householdFailure })
        #expect(pairedHome == .home)
        #expect(startupFailure == .startupFailure)
        #expect(constructorFailure == .householdFailure)
        #expect(([pairing, unavailable, corrupt, profile, startupFailure, constructorFailure] + householdFailures)
            .allSatisfy { $0.reportsSettled })
        #expect(!([pending, selecting, pairedHome] + pairedOpening).contains { $0.reportsSettled })
    }

    @Test("paired construction failure is terminal, reports once, and remains retryable")
    func pairedConstructionFailureSettlesAndRetries() async throws {
        struct ExpectedFailure: Error {}
        let secure = InMemorySecureStore()
        let household = try #require(HouseholdSession(
            host: "Launch failure household", hostDeviceID: nil,
            linkKey: Data(repeating: 0x61, count: 32), libraryKey: Data(repeating: 0x62, count: 32)
        ))
        #expect(HouseholdSessionStore(secure: secure).save(household))
        let local = FileManager.default.temporaryDirectory.appending(path: "launch-failure-local-\(UUID())")
        let paired = FileManager.default.temporaryDirectory.appending(path: "launch-failure-paired-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: local)
            try? FileManager.default.removeItem(at: paired)
        }
        let state = MobileAppState(
            secure: secure, http: MobileCommandEdge(), edgeURL: URL(string: "https://launch-failure.test")!,
            localLibraryDirectory: local, pairedLibraryRootDirectory: paired
        )
        var shouldFail = true
        state.testingHouseholdOpenProbe = { _ in
            if shouldFail { throw ExpectedFailure() }
        }
        await state.start()

        #expect(state.sessionState == .available)
        #expect(state.pairedLibrarySession == nil)
        #expect(state.householdOpenError != nil)
        let failure = Self.destination(state: state)
        var payloads: [(PerformanceAudit.Stage, PerformanceAudit.Route)] = []
        let telemetry = MobileLaunchTelemetry(reportPayload: { payloads.append(($0, $1)) })
        if failure.reportsSettled { telemetry.report(.settled, route: .other) }
        if failure.reportsSettled { telemetry.report(.settled, route: .other) }
        #expect(payloads.map(\.0) == [.settled])
        #expect(payloads.map(\.1) == [.other])

        shouldFail = false
        state.retryHouseholdLibrary()
        for _ in 0..<200 where state.pairedLibrarySession == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.householdOpenError == nil)
        #expect(state.pairedLibrarySession != nil)
    }

    private static let client = TMDBClient(httpClient: MobileProductionSmokeHTTP(), apiKey: "")

    private static func destination(
        session: MobileAppState.SessionState, paired: PairedLibrarySession.Status? = nil,
        isSelectingProfile: Bool = false, hasLibrary: Bool = false, householdOpenError: Bool = false
    ) -> MobileLaunchDestination {
        MobileLaunchSnapshot(
            didStart: true, sessionState: session, isContinuingLocally: false, hasLibrary: hasLibrary,
            hasStartupError: false, hasHouseholdOpenError: householdOpenError,
            hasPairedSession: paired != nil, pairedStatus: paired,
            isSelectingProfile: isSelectingProfile
        ).destination
    }

    private static func destination(state: MobileAppState) -> MobileLaunchDestination {
        MobileLaunchSnapshot(
            didStart: state.didStart, sessionState: state.sessionState,
            isContinuingLocally: state.isContinuingLocally, hasLibrary: state.library != nil,
            hasStartupError: state.startupError != nil, hasHouseholdOpenError: state.householdOpenError != nil,
            hasPairedSession: state.pairedLibrarySession != nil, pairedStatus: state.pairedLibrarySession?.status,
            isSelectingProfile: state.pairedLibrarySession?.isSelectingProfile ?? false
        ).destination
    }

    private static func shelf(_ id: Int, title: String) -> DiscoveryShelf {
        DiscoveryShelf(
            id: "shelf-\(id)", title: title,
            items: [MediaItem(
                identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                posterPath: "/\(id).jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
            )]
        )
    }

    private static func phaseName(_ phase: MobileHomeModel.Phase) -> String {
        switch phase {
        case .idle: "idle"
        case .loading: "loading"
        case .loaded(let shelves): "loaded:\(shelves.first?.title ?? "empty")"
        case .restricted: "restricted"
        case .failed: "failed"
        }
    }
}

private actor MobileRouteUpgradeHTTP: HTTPClient {
    private(set) var count = 0

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        count += 1
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 426, httpVersion: nil, headerFields: nil)!)
    }
}
