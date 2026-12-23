@testable import Den
import AetherEngine
import Combine
import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing
import UIKit
@preconcurrency import AVFoundation
// Playback authority and source-switching regressions intentionally share the same fixture helpers.
// swiftlint:disable file_length

@Suite("Mobile screen mirror reporting")
struct MobileScreenMirrorReportingTests {
    private func target(_ sessionID: UUID = UUID(), owner: DenSystemPlaybackOwner? = nil)
        -> MobileSystemPlaybackAuthority {
        .init(sessionID: sessionID, owner: owner)
    }

    @Test("receiver discovery does not require an app-owned receiver scene or treat recording as mirroring")
    func receiverDiscovery() {
        let source = NSObject()
        let unrelatedSource = NSObject()
        let receiverWithoutScene = NSObject()
        let unrelatedReceiver = NSObject()

        let unrelated = MobileScreenMirrorReading(source: source, receivers: [
            MobileScreenMirrorReceiver(unrelatedReceiver, mirroredSource: unrelatedSource),
        ])
        let exact = MobileScreenMirrorReading(source: source, receivers: [
            MobileScreenMirrorReceiver(receiverWithoutScene, mirroredSource: source),
        ])
        let recordingOnly = MobileScreenMirrorReading(source: source, receivers: [])

        #expect(!unrelated.isMirrored)
        #expect(exact.isMirrored)
        #expect(!recordingOnly.isMirrored)
    }

    @Test("moving an attached player scene recomputes against its new source screen")
    func sourceSceneMovement() {
        let firstSource = NSObject()
        let secondSource = NSObject()
        let receiver = NSObject()
        let receivers = [MobileScreenMirrorReceiver(receiver, mirroredSource: firstSource)]
        var reports = MobileScreenMirrorReportState()

        let target = target()
        #expect(reports.changedValue(for: .init(source: firstSource, receivers: receivers),
                                     target: target) == true)
        #expect(reports.changedValue(for: .init(source: secondSource, receivers: receivers),
                                     target: target) == false)
        #expect(reports.changedValue(for: .init(source: nil, receivers: receivers), target: target) == nil,
                "detaching after the moved scene's false report must not republish")
    }

    @Test("attachment, receiver changes, and ordinary renders publish only changed answers")
    func unchangedReportDeduplication() {
        let source = NSObject()
        let receiver = NSObject()
        let mirrored = [MobileScreenMirrorReceiver(receiver, mirroredSource: source)]
        var reports = MobileScreenMirrorReportState()

        let target = target()
        #expect(reports.changedValue(for: .init(source: source, receivers: []), target: target) == false)
        #expect(reports.changedValue(for: .init(source: source, receivers: []), target: target) == nil)
        #expect(reports.changedValue(for: .init(source: source, receivers: mirrored), target: target) == true)
        #expect(reports.changedValue(for: .init(source: source, receivers: mirrored), target: target) == nil)
        #expect(reports.changedValue(for: .init(source: source, receivers: []), target: target) == false)
        #expect(reports.changedValue(for: .init(source: nil, receivers: []), target: target) == nil)
    }

    @MainActor
    @Test("scene-capture callback drives receiver connect and disconnect without treating recording as mirroring")
    func sceneCaptureDelivery() {
        let source = NSObject()
        let receiver = NSObject()
        var mirrored = false
        var values: [Bool] = []
        let reporter = MobileScreenMirrorReporterView(
            target: target(), onChange: { values.append($0) },
            readingProvider: {
                .init(source: source, receivers: mirrored
                    ? [MobileScreenMirrorReceiver(receiver, mirroredSource: source)] : [])
            }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(reporter)

        #expect(values == [false])
        mirrored = true
        reporter.sceneCaptureStateDidChange()
        #expect(values == [false, true])
        mirrored = false
        reporter.sceneCaptureStateDidChange()
        #expect(values == [false, true, false])

        // A recording transition invokes the same callback but has no mirrored receiver, so it stays false.
        reporter.sceneCaptureStateDidChange()
        #expect(values == [false, true, false])
    }

    @MainActor
    @Test("real legacy and modern scene delegate callbacks deliver mounted geometry updates")
    func mountedSceneGeometryDelivery() throws {
        let center = NotificationCenter.default
        let playerScene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let source = NSObject()
        let receiver = NSObject()
        var mirrored = false
        var values: [Bool] = []
        let reporter = MobileScreenMirrorReporterView(
            target: target(), onChange: { values.append($0) }, notificationCenter: center,
            sceneProvider: { playerScene },
            readingProvider: {
                .init(source: source, receivers: mirrored
                    ? [MobileScreenMirrorReceiver(receiver, mirroredSource: source)] : [])
            }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(reporter)

        #expect(values == [false])
        mirrored = true
        let delegate = MobileWindowSceneDelegate()
        delegate.windowScene(
            playerScene, didUpdate: playerScene.coordinateSpace,
            interfaceOrientation: playerScene.interfaceOrientation,
            traitCollection: playerScene.traitCollection
        )
        #expect(values == [false, true])

        if #available(iOS 26.0, *) {
            mirrored = false
            delegate.windowScene(playerScene, didUpdateEffectiveGeometry: playerScene.effectiveGeometry)
            #expect(values == [false, true, false])
        }
    }

    @MainActor
    @Test("PiP failure overlay identity changes for either owner or session authority")
    func pictureInPictureFailureOverlayAuthority() throws {
        let engine = try AetherEngine()
        let first = DenSystemPlaybackOwner(engine: engine)
        let second = DenSystemPlaybackOwner(engine: engine)
        let session = UUID()
        let initial = MobileSystemPlaybackAuthority(sessionID: session, owner: first)

        #expect(initial != MobileSystemPlaybackAuthority(sessionID: session, owner: second))
        #expect(initial != MobileSystemPlaybackAuthority(sessionID: UUID(), owner: first))
        first.stop()
        second.stop()
    }

    @MainActor
    @Test("mounted reporter republishes initial true and false to replacement owners")
    func mountedOwnerReplacement() {
        let source = NSObject()
        let receiver = NSObject()
        let firstOwner = NSObject()
        let secondOwner = NSObject()
        let sessionID = UUID()
        var mirrored = true
        var first: [Bool] = []
        var second: [Bool] = []
        var third: [Bool] = []
        var readingCount = 0
        let reporter = MobileScreenMirrorReporterView(
            target: .init(sessionID: sessionID, ownerID: ObjectIdentifier(firstOwner)),
            onChange: { first.append($0) },
            readingProvider: {
                readingCount += 1
                return .init(source: source, receivers: mirrored
                    ? [MobileScreenMirrorReceiver(receiver, mirroredSource: source)] : [])
            }
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        window.addSubview(reporter)

        #expect(first == [true])
        #expect(readingCount == 1)
        reporter.update(
            target: .init(sessionID: sessionID, ownerID: ObjectIdentifier(secondOwner)),
            onChange: { second.append($0) }
        )
        #expect(second == [true])
        #expect(readingCount == 2)
        reporter.update(
            target: .init(sessionID: sessionID, ownerID: ObjectIdentifier(secondOwner)),
            onChange: { second.append($0) }
        )
        #expect(readingCount == 2, "ordinary same-authority renders do not enumerate attached screens")
        reporter.report()
        #expect(second == [true], "ordinary updates for the same owner stay deduplicated")
        mirrored = false
        reporter.report()
        #expect(second == [true, false])
        reporter.update(
            target: .init(sessionID: UUID(), ownerID: ObjectIdentifier(secondOwner)),
            onChange: { third.append($0) }
        )
        #expect(third == [false])
    }
}

@MainActor
private final class MobileRetirementRecorder {
    var values: [UUID] = []
    var events: [String] = []
}

@MainActor
private final class MobileSharePlayRecorder: MobileSharePlayPlayerCoordinating {
    private(set) var follows: [UUID] = []
    private(set) var registrations: [(follow: UUID, player: ObjectIdentifier)] = []
    private(set) var cancelled: [UUID] = []

    func follow(_ players: AnyPublisher<AVPlayer?, Never>) -> AnyCancellable {
        let id = UUID()
        follows.append(id)
        let subscription = players.sink { [weak self] player in
            guard let player else { return }
            self?.registrations.append((id, ObjectIdentifier(player)))
        }
        return AnyCancellable { [weak self] in
            subscription.cancel()
            self?.cancelled.append(id)
        }
    }
}

@MainActor
private final class WeakMobilePlayerReference {
    weak var value: MobileNativePlayerSession?

    init(_ value: MobileNativePlayerSession?) {
        self.value = value
    }
}

private actor MobileSaveGate {
    private nonisolated let entered = MobileFixtureSignal("save gate entries")
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered.increment()
        await withCheckedContinuation { continuation = $0 }
    }

    nonisolated func waitUntilEntered() async throws {
        try await entered.wait()
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

/// The shared session's start timeout, in the clock the touch player's tests advance.
private let mobileStartTimeout = Duration.seconds(PlaybackSession.startTimeout)

/// Drives AetherEngine's public failure value through the real mobile adapter without opening media. The adapter,
/// wrapper, and playback session are production types; only the external I/O completion is deterministic.
@MainActor
private final class MobileAetherOutcomeScript {
    private var outcomes: [PlaybackErrorInfo?]
    private var loadResults: [Bool]
    private(set) var current: PlaybackErrorInfo?
    private(set) var loadedURLs: [URL] = []
    private let loads = MobileFixtureSignal("Aether script loads")

    init(outcomes: [PlaybackErrorInfo?], loadResults: [Bool]) {
        self.outcomes = outcomes
        self.loadResults = loadResults
        current = outcomes.first.flatMap { $0 }
    }

    func load(_ url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        _ = headers
        _ = startAt
        loadedURLs.append(url)
        current = outcomes.isEmpty ? nil : outcomes.removeFirst()
        loads.increment()
        return loadResults.isEmpty ? true : loadResults.removeFirst()
    }

    func waitForLoads(_ count: Int) async throws {
        try await loads.wait(atLeast: count)
    }
}

private actor EpisodeFixtureTaskGate {
    private nonisolated let entered = MobileFixtureSignal("episode task gate entries")
    private var continuation: CheckedContinuation<Void, Never>?

    func hold() async {
        entered.increment()
        await withCheckedContinuation { continuation = $0 }
    }

    nonisolated func waitUntilEntered() async throws {
        try await entered.wait()
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class MobileFinalReceiptGate {
    private let holdsFirst: Bool
    private var decisions: [Bool]
    private let arrivals = MobileFixtureSignal("final receipt arrivals")
    private let completions = MobileFixtureSignal("final receipt completions")
    private var continuation: CheckedContinuation<Void, Never>?

    init(holdsFirst: Bool = false, decisions: [Bool] = [true]) {
        self.holdsFirst = holdsFirst
        self.decisions = decisions
    }

    func persist(_ operation: @escaping @MainActor @Sendable () async -> Bool) async -> Bool {
        arrivals.increment()
        if holdsFirst, arrivals.value == 1 {
            await withCheckedContinuation { continuation = $0 }
        }
        let decision = decisions.isEmpty ? true : decisions.removeFirst()
        let receipt = decision ? await operation() : false
        completions.increment()
        return receipt
    }

    func waitForArrivals(_ count: Int) async throws {
        try await arrivals.wait(atLeast: count)
    }

    func waitForCompletions(_ count: Int) async throws {
        try await completions.wait(atLeast: count)
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    func count() -> Int { arrivals.value }
}

private struct EpisodeHandoffFixture {
    let episodes: EpisodeLibraryModel
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let series: MediaItem
}

private struct EpisodeHandoffConfiguration {
    let episodeCount: Int
    let crossesSeason: Bool
    let resolver: HandoffResolver
    let includesShape: Bool
    let includesSequentialRow: Bool
    let initialProgress: Double
    let initialSeconds: Double
    let initialPlaying: Bool
    let initialViewing: Int
    let includesInitialRow: Bool
}

private enum HandoffLookupFailure: CaseIterable, CustomStringConvertible {
    case failed
    case unavailable
    case unknown
    case unsupported
    case limited
    case empty
    case invalidSources

    var description: String {
        switch self {
        case .failed: "failed"
        case .unavailable: "unavailable"
        case .unknown: "unknown"
        case .unsupported: "unsupported"
        case .limited: "limited"
        case .empty: "confirmed empty"
        case .invalidSources: "invalid sources"
        }
    }

    var resolution: MobilePlaybackSourceResolution {
        switch self {
        case .failed: .failed("The next episode could not be reached. Try again.")
        case .unavailable: .unavailable("The next episode has no available source.")
        case .unknown: .unknown("The next episode source check did not finish.")
        case .unsupported: .unsupported("This profile cannot check the next episode.")
        case .limited: .limited("The source service is limiting new checks.")
        case .empty: .sources([])
        case .invalidSources: .sources([MobilePlaybackSource(id: "", label: "")])
        }
    }
}

private struct HandoffCoordinatorWaitFailure: Error, CustomStringConvertible {
    let timeout: Duration
    let phase: MobileNativePlaybackCoordinator.Phase
    let choices: Int
    let pickerPresented: Bool
    let playerPhase: MobileNativePlayerSession.Phase?

    var description: String {
        "handoff failure was not published within \(timeout); phase=\(phase), choices=\(choices), "
            + "pickerPresented=\(pickerPresented), playerPhase=\(String(describing: playerPhase))"
    }
}

@MainActor
private struct PairedReceiptFixture {
    let player: MobileNativePlayerSession
    let backend: HandoffPlaybackBackend
    let gate: MobileFinalReceiptGate
    let library: LibraryModel
    let item: MediaItem
    let paired: PairedLibrarySession
    let authorityRevision: Int
}

/// A fixture-owned level that tests await instead of polling. Producers raise it from any isolation, by counting
/// occurrences (`increment()`) or by publishing a current level (`set(_:)`). Each waiter is resumed exactly once:
/// when the level reaches its target, at its deadline, or when its task is cancelled.
private final class MobileFixtureSignal: Sendable {
    struct Timeout: Error, CustomStringConvertible {
        let event: String
        let target: Int
        let timeout: Duration
        let observed: Int

        var description: String {
            "Timed out after \(timeout) waiting for \(event) >= \(target); observed \(observed)"
        }
    }

    private struct Waiter: Sendable {
        let target: Int
        let continuation: CheckedContinuation<Void, any Error>
        let timeoutTask: Task<Void, Never>
    }

    private struct State: Sendable {
        var value: Int
        var waiters: [UUID: Waiter] = [:]

        mutating func takeSatisfied() -> [Waiter] {
            let ready = waiters.filter { $0.value.target <= value }
            for id in ready.keys { waiters[id] = nil }
            return Array(ready.values)
        }
    }

    private enum Registration { case satisfied, cancelled, waiting }

    let event: String
    private let state: Mutex<State>

    init(_ event: String, value: Int = 0) {
        self.event = event
        state = Mutex(State(value: value))
    }

    var value: Int { state.withLock(\.value) }
    var pendingWaiterCount: Int { state.withLock { $0.waiters.count } }

    func increment() {
        resume(state.withLock { state in
            state.value += 1
            return state.takeSatisfied()
        })
    }

    func set(_ value: Int) {
        resume(state.withLock { state in
            state.value = value
            return state.takeSatisfied()
        })
    }

    func wait(atLeast target: Int = 1, timeout: Duration = .seconds(5)) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let registration = state.withLock { state -> Registration in
                    if state.value >= target { return .satisfied }
                    if Task.isCancelled { return .cancelled }
                    let timeoutTask = Task { [weak self] in
                        do {
                            try await Task.sleep(for: timeout)
                        } catch {
                            return
                        }
                        self?.expire(id, after: timeout)
                    }
                    state.waiters[id] = Waiter(target: target, continuation: continuation, timeoutTask: timeoutTask)
                    return .waiting
                }
                switch registration {
                case .satisfied: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .waiting: break
                }
            }
        } onCancel: {
            cancel(id)
        }
    }

    private func resume(_ ready: [Waiter]) {
        for waiter in ready {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume()
        }
    }

    private func expire(_ id: UUID, after timeout: Duration) {
        let expired = state.withLock { state in
            state.waiters.removeValue(forKey: id).map { (waiter: $0, observed: state.value) }
        }
        guard let expired else { return }
        expired.waiter.continuation.resume(throwing: Timeout(
            event: event, target: expired.waiter.target, timeout: timeout, observed: expired.observed
        ))
    }

    private func cancel(_ id: UUID) {
        guard let waiter = state.withLock({ $0.waiters.removeValue(forKey: id) }) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: CancellationError())
    }
}

private struct MobilePlaybackWaitTimeout: Error, CustomStringConvertible {
    let expected: String
    let timeout: Duration
    let observed: String

    var description: String {
        "Timed out after \(timeout) waiting for \(expected); observed \(observed)"
    }
}

/// Observes product state that publishes no fixture event. It sleeps between checks instead of re-enqueuing, and
/// fails with the expected and observed state at its deadline, or as soon as its task is cancelled.
@MainActor
private func waitForPlaybackState(
    _ expected: String, timeout: Duration = .seconds(5),
    observed: () async -> String, until condition: () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !(await condition()) {
        try Task.checkCancellation()
        guard clock.now < deadline else {
            throw MobilePlaybackWaitTimeout(expected: expected, timeout: timeout, observed: await observed())
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Suite("Mobile native playback")
@MainActor
// This suite keeps the capability-safe source, handoff and player regressions together.
// swiftlint:disable:next type_body_length
struct MobileNativePlaybackTests {
    private func managedRoutes() -> OriginRoutes {
        let routes = OriginRoutes(defaults: UserDefaults(suiteName: "mobile-managed-ticket-\(UUID())")!)
        routes.update(table: RoutesTable(services: ["den": [.init(url: "https://hearth.example/den")]]))
        return routes
    }

    @Test("on the AVPlayer path a cancelled countdown stays cancelled for the play; a dropped one comes back")
    func avPlayerAutoSkipSeekOccurrence() async throws {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let choice = source("auto-skip-avplayer", "Auto Skip AVPlayer")
        let stream = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.example/auto-skip.mp4")!,
            title: choice.label, container: .mp4
        )
        let intro = SkipSegment(kind: .intro, start: 10, end: 70)
        let backend = HandoffPlaybackBackend(initialProgress: .init(time: 20, duration: 2_400))
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: [.init(stream: stream)]),
            item: item(type: .movie), episode: nil, startAt: 0,
            state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: PairedPlaybackPreferences(autoSkipSegments: true),
            initialSkipSegments: SkipSegments([.intro: intro]),
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistProgressReceipt: { _ in false }
        )
        defer { player.stopWithoutSaving() }
        let chrome = view(player).playerChromeMounts
        #expect(chrome.skipActions && !chrome.universalTransport,
                "the mainstream AVPlayer composition must mount skip actions without Aether transport")

        try await backend.waitUntilPlaying()
        try await waitForPlaybackState(
            "the first AVPlayer auto-skip warning", observed: { "\(String(describing: player.autoSkipPrompt))" },
            until: { player.autoSkipPrompt != nil }
        )
        // Seeking out drops the countdown without settling it, so coming back counts down again.
        player.seek(to: 80)
        player.seek(to: 20)
        backend.advance(to: 20, duration: 2_400)
        try await waitForPlaybackState(
            "a fresh warning after an unsampled seek out and back",
            observed: { "\(String(describing: player.autoSkipPrompt))" },
            until: { player.autoSkipPrompt?.segment == intro }
        )

        // Keep watching lasts the whole play, as on the TV and the web: leaving and re-entering earns no new one.
        player.cancelPendingAutoSkip()
        player.seek(to: 80)
        backend.advance(to: 80, duration: 2_400)
        player.seek(to: 20)
        backend.advance(to: 20, duration: 2_400)
        try await waitForPlaybackState(
            "the intro offered again with its button only",
            observed: { "\(String(describing: player.activeSkip)) \(String(describing: player.autoSkipPrompt))" },
            until: { player.activeSkip == intro }
        )
        #expect(player.autoSkipPrompt == nil, "a cancelled kind is not counted down again")
    }

    @Test("a scan that lands after the first reads still gives the current play its Skip button")
    func currentPlayPicksUpSegmentsDetectedAfterTheFirstReads() async throws {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let choice = source("late-scan", "Late Scan")
        let stream = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.example/late-scan.mp4")!,
            title: choice.label, container: .mp4
        )
        let intro = SkipSegment(kind: .intro, start: 10, end: 70)
        let outro = SkipSegment(kind: .outro, start: 2_300, end: 2_400)
        let reads = LateScanSkipReads(detected: SkipSegments([.intro: intro, .outro: outro]), afterReads: 3)
        let backend = HandoffPlaybackBackend(initialProgress: .init(time: 20, duration: 2_400))
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: [.init(stream: stream)]),
            item: item(type: .movie), episode: nil, startAt: 0,
            state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: PairedPlaybackPreferences(autoSkipSegments: false),
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistProgressReceipt: { _ in false },
            loadSkipSegments: { _, _, _, _ in await reads.next() },
            skipRefreshDelays: [.milliseconds(1), .milliseconds(1)]
        )
        defer { player.stopWithoutSaving() }
        try await backend.waitUntilPlaying()
        try await waitForPlaybackState(
            "the Skip button for a scan detected after the first two reads",
            observed: { "activeSkip=\(String(describing: player.activeSkip)), reads=\(reads.count)" },
            until: {
                // The Skip button follows playhead ticks, so keep the fixture ticking until the answer lands.
                backend.advance(to: 20, duration: 2_400)
                return player.activeSkip == intro
            }
        )
        #expect(reads.count == 3, "initial, aligned and one refresh; a complete answer stops the refreshes")
    }

    @Test("a missing fixture event times out with its observed level and releases its waiter",
          .timeLimit(.minutes(1)))
    func missingFixtureEventIsBounded() async {
        let signal = MobileFixtureSignal("fixture events")
        signal.increment()
        let clock = ContinuousClock()
        let started = clock.now
        do {
            try await signal.wait(atLeast: 2, timeout: .milliseconds(20))
            Issue.record("a missing fixture event must time out")
        } catch let timeout as MobileFixtureSignal.Timeout {
            #expect(timeout.event == "fixture events")
            #expect(timeout.target == 2)
            #expect(timeout.observed == 1)
        } catch {
            Issue.record("unexpected fixture event error: \(error)")
        }
        #expect(started.duration(to: clock.now) < .seconds(1))
        #expect(signal.pendingWaiterCount == 0)
    }

    @Test("a fixture event waits for its current level and resumes once it is reached", .timeLimit(.minutes(1)))
    func fixtureEventFollowsCurrentLevel() async throws {
        let signal = MobileFixtureSignal("fixture level", value: 1)
        try await signal.wait()
        signal.set(0)
        let waiting = Task { try await signal.wait() }
        try await waitForPlaybackState(
            "one registered waiter", observed: { "\(signal.pendingWaiterCount)" },
            until: { signal.pendingWaiterCount == 1 }
        )
        signal.set(1)
        try await waiting.value
        #expect(signal.pendingWaiterCount == 0)
    }

    @Test("a cancelled fixture event wait throws promptly and releases its waiter", .timeLimit(.minutes(1)))
    func cancelledFixtureEventIsReleased() async throws {
        let signal = MobileFixtureSignal("fixture events")
        let waiting = Task { try await signal.wait(timeout: .seconds(30)) }
        try await waitForPlaybackState(
            "one registered waiter", observed: { "\(signal.pendingWaiterCount)" },
            until: { signal.pendingWaiterCount == 1 }
        )
        let clock = ContinuousClock()
        let started = clock.now
        waiting.cancel()
        do {
            try await waiting.value
            Issue.record("a cancelled fixture event wait must throw CancellationError")
        } catch is CancellationError {
            #expect(started.duration(to: clock.now) < .seconds(1))
        } catch {
            Issue.record("unexpected cancelled fixture event error: \(error)")
        }
        #expect(signal.pendingWaiterCount == 0)
    }

    @Test("a missing playback state reports what it observed, and cancellation stops the wait",
          .timeLimit(.minutes(1)))
    func playbackStateWaitIsBounded() async {
        do {
            try await waitForPlaybackState(
                "a playback state", timeout: .milliseconds(20), observed: { "state=missing" }, until: { false }
            )
            Issue.record("a missing playback state must time out")
        } catch let timeout as MobilePlaybackWaitTimeout {
            #expect(timeout.expected == "a playback state")
            #expect(timeout.observed == "state=missing")
        } catch {
            Issue.record("unexpected playback state wait error: \(error)")
        }

        let waiting = Task { @MainActor in
            try await waitForPlaybackState(
                "a playback state", timeout: .seconds(30), observed: { "state=missing" }, until: { false }
            )
        }
        let clock = ContinuousClock()
        let started = clock.now
        waiting.cancel()
        do {
            try await waiting.value
            Issue.record("a cancelled playback state wait must throw CancellationError")
        } catch is CancellationError {
            #expect(started.duration(to: clock.now) < .seconds(1))
        } catch {
            Issue.record("unexpected cancelled playback state wait error: \(error)")
        }
    }

    @Test("actual Aether outcome crosses both production adapters")
    func productionAetherFailureAdapter() async throws {
        let outcome = PlaybackErrorInfo(
            kind: .sourceRefused, message: "origin refused", underlyingCode: 403
        )
        let script = MobileAetherOutcomeScript(outcomes: [outcome], loadResults: [false])
        let adapter = MobileAetherBackend(
            engine: try AetherEngine(), failureInfo: { script.current },
            load: { await script.load($0, headers: $1, startAt: $2) }
        )
        let backend = MobilePlaybackBackend(implementation: adapter, replacementFactory: { _ in adapter })
        _ = await backend.load(url: URL(string: "https://hearth.example/p/forwarded")!, headers: nil, startAt: 0)
        let expected = PlaybackFailure(kind: "sourceRefused", code: 403)
        #expect(adapter.failure == expected)
        #expect(backend.failure == expected)
    }

    @Test("mobile Aether health maps only engine-authoritative fields")
    func productionAetherHealthSnapshot() {
        let live = LiveTelemetry(
            instantBitrateMbps: 18, averageBitrateMbps: 16, audioBridgeBitrateMbps: nil,
            observedFps: nil, droppedFrameCount: 4, forwardBufferSeconds: 0.75,
            cachedBytes: nil, networkThroughputMbps: 40,
            networkTransferredBytes: nil, avSyncGapMs: 12, producerRestartCount: 2,
            muxedBytesLifetime: 0, serverBytesSentLifetime: 0, serverRequestCount: 0,
            demuxerBytesFetched: 0, audioBridgeLiveBytes: 0, rssMb: 100
        )
        let snapshot = MobileAetherBackend.telemetry(live, softwareDecode: false)
        #expect(snapshot.engine == "AetherEngine")
        #expect(snapshot.bitrateMbps == 18)
        #expect(snapshot.throughputMbps == 40)
        #expect(snapshot.bufferSeconds == 0.75)
        #expect(snapshot.droppedFrames == 4)
        #expect(snapshot.softwareDecode == false)
        #expect(snapshot.underruns == nil, "Aether exposes live stall state, not a cumulative stall counter")
    }

    @Test("health aggregation is bounded and does not invent unsupported backend facts")
    func mobilePlaybackHealthAggregation() {
        var health = MobilePlaybackHealthAccumulator()
        health.sample(
            .init(engine: "AetherEngine", bufferSeconds: 4, droppedFrames: 2, softwareDecode: true),
            stall: PlaybackStall.none, at: .seconds(1)
        )
        health.sample(
            .init(engine: "AetherEngine", bufferSeconds: 0.5, droppedFrames: 5, softwareDecode: true),
            stall: .rebuffering, at: .seconds(2)
        )
        health.sample(nil, stall: PlaybackStall.none, at: .seconds(3.25))
        let aether = health.facts(at: .seconds(4), appPlaybackInstances: 1)
        #expect(aether.sampledMinBufferMs == 500)
        #expect(aether.droppedFrames == 5)
        #expect(aether.underruns == 1)
        #expect(aether.rebufferMs == 1_250)
        #expect(aether.decode == .software)
        #expect(aether.appPlaybackInstances == 1)

        var native = MobilePlaybackHealthAccumulator()
        native.sample(
            .init(engine: "AVPlayer", bufferSeconds: 3, droppedFrames: 1, underruns: 2),
            stall: nil, at: .seconds(1)
        )
        let avPlayer = native.facts(at: .seconds(2), appPlaybackInstances: 1)
        #expect(avPlayer.underruns == 2)
        #expect(avPlayer.rebufferMs == nil, "AVPlayer has no authoritative cumulative stall duration")
        #expect(avPlayer.decode == nil, "AVPlayer does not expose hardware/software decode mode")

        var bounded = MobilePlaybackHealthAccumulator()
        bounded.sample(
            .init(engine: "bounded", bufferSeconds: 1_000_000, droppedFrames: .max, underruns: .max),
            stall: .rebuffering, at: .zero
        )
        let caps = bounded.facts(at: .seconds(40_000), appPlaybackInstances: .max)
        #expect(caps.sampledMinBufferMs == PerformanceAudit.WireBound.durationMs)
        #expect(caps.droppedFrames == PerformanceAudit.WireBound.droppedFrames)
        #expect(caps.underruns == PerformanceAudit.WireBound.eventCounter)
        #expect(caps.rebufferMs == PerformanceAudit.WireBound.networkDurationMs)
        #expect(caps.appPlaybackInstances == PerformanceAudit.WireBound.appPlaybackInstances)
    }

    @Test("mobile health reads are admitted only on the bounded cadence or explicit boundaries")
    func mobilePlaybackHealthCadence() {
        let start = ContinuousClock.now
        var cadence = MobilePlaybackHealthCadence()
        let forcedStart = cadence.claim(at: start, force: true)
        #expect(forcedStart)
        let duplicateStart = cadence.claim(at: start, force: false)
        #expect(!duplicateStart)
        let earlyRead = cadence.claim(at: start.advanced(by: .seconds(1.999)), force: false)
        #expect(!earlyRead)
        let boundedRead = cadence.claim(at: start.advanced(by: .seconds(2)), force: false)
        #expect(boundedRead)
        let forcedBoundary = cadence.claim(at: start.advanced(by: .seconds(2.001)), force: true)
        #expect(forcedBoundary)
        let readBeforeResetBoundary = cadence.claim(at: start.advanced(by: .seconds(4)), force: false)
        #expect(!readBeforeResetBoundary,
                "a forced boundary resets the next bounded read")
    }

    @Test("app playback instance accounting follows production open, fallback and delayed retirement")
    func mobilePlaybackInstanceLifecycle() async {
        let registry = MobilePlaybackInstanceRegistry()
        let firstSeam = HandoffPlaybackBackend(loadResults: [true])
        let fallbackSeam = HandoffPlaybackBackend(loadResults: [true])
        let replacements = [fallbackSeam]
        var replacementIndex = 0
        let first = MobilePlaybackBackend(
            implementation: firstSeam,
            replacementFactory: { _ in
                defer { replacementIndex += 1 }
                return replacements.indices.contains(replacementIndex) ? replacements[replacementIndex] : nil
            },
            instanceRegistry: registry
        )
        let url = URL(string: "https://media.example/instance.mp4")!

        #expect(await first.load(url: url, headers: nil, startAt: 0))
        #expect(first.appPlaybackInstanceCount == 1)

        let failed = MobilePlaybackBackend(
            implementation: HandoffPlaybackBackend(loadResults: [false]),
            replacementFactory: { _ in nil }, instanceRegistry: registry
        )
        #expect(!(await failed.load(url: url, headers: nil, startAt: 0)))
        #expect(first.appPlaybackInstanceCount == 1, "failed opens must not enter the registry")
        failed.stop()
        failed.stop()
        #expect(first.appPlaybackInstanceCount == 1, "closing an unopened backend is idempotent")

        #expect(first.configure(for: planCandidate("fallback", ready: true).stream))
        #expect(first.appPlaybackInstanceCount == 0, "fallback configuration closes the prior open")
        #expect(await first.load(url: url, headers: nil, startAt: 0))

        let concurrent = MobilePlaybackBackend(
            implementation: HandoffPlaybackBackend(loadResults: [true]),
            replacementFactory: { _ in nil }, instanceRegistry: registry
        )
        #expect(await concurrent.load(url: url, headers: nil, startAt: 0))
        #expect(first.appPlaybackInstanceCount == 2)

        let retirement = first.retirementPlan()
        retirement.detach()
        #expect(first.appPlaybackInstanceCount == 2,
                "an app-owned backend remains alive until delayed retirement finalizes")
        retirement.finalize()
        retirement.finalize()
        #expect(concurrent.appPlaybackInstanceCount == 1, "retirement finalization is idempotent")
        concurrent.stop()
        concurrent.stop()
        #expect(concurrent.appPlaybackInstanceCount == 0, "ordinary stop is idempotent")
    }

    @Test("a cancellation-insensitive load cannot reopen after retirement finalized")
    func lateLoadCannotReopenAfterRetirement() async throws {
        let registry = MobilePlaybackInstanceRegistry()
        let seam = HandoffPlaybackBackend(hangingLoads: 1)
        seam.stopReleasesHungLoad = false
        let backend = MobilePlaybackBackend(
            implementation: seam, replacementFactory: { _ in seam }, instanceRegistry: registry
        )
        let url = URL(string: "https://media.example/held-retirement.mp4")!
        let load = Task { await backend.load(url: url, headers: nil, startAt: 0) }
        try await waitForPlaybackState(
            "the cancellation-insensitive load to begin", observed: { "loads=\(seam.loadCount)" },
            until: { seam.loadCount == 1 }
        )

        let retirement = backend.retirementPlan()
        retirement.finalize()
        #expect(backend.appPlaybackInstanceCount == 0)
        #expect(seam.stopCount == 1, "retirement must stop the held implementation once")

        seam.releaseHungLoad(returning: true)
        #expect(await load.value == false, "a successful answer after finalization has no load authority")
        #expect(backend.appPlaybackInstanceCount == 0, "the stale success must not enter the production registry")
        #expect(seam.stopCount == 2, "the late success must be stopped again after it mutates the retired engine")
    }

    @Test("cancelling the production Aether adapter load cannot replace the source")
    func productionAetherCancellationFence() async throws {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let choice = source("cancelled", "Cancelled")
        let firstURL = URL(string: "https://media.example/cancelled.mkv")!
        let siblingURL = URL(string: "https://media.example/untouched.mkv")!
        let gate = MobileSaveGate()
        let script = MobileAetherOutcomeScript(outcomes: [], loadResults: [false])
        let adapter = MobileAetherBackend(
            engine: try AetherEngine(), failureInfo: { script.current },
            load: { url, headers, startAt in
                await gate.hold()
                return await script.load(url, headers: headers, startAt: startAt)
            }
        )
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: [
                .init(stream: .init(id: choice.id, origin: .addon, url: firstURL,
                                    title: choice.label, container: .mkv)),
                .init(stream: .init(id: "untouched", origin: .addon, url: siblingURL,
                                    title: "Untouched", container: .mkv)),
            ]),
            item: item(type: .movie), episode: nil, startAt: 0,
            state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: preferences,
            backend: MobilePlaybackBackend(implementation: adapter, replacementFactory: { _ in adapter }),
            persistProgressReceipt: { _ in false }
        )
        try await gate.waitUntilEntered()
        player.stopWithoutSaving()
        await gate.release()
        try await script.waitForLoads(1)
        await Task.yield()
        #expect(script.loadedURLs == [firstURL])
    }

    private func routedRoutes(
        services: [String: [RoutesTable.Entry]], winners: [String: RoutesTable.Entry]
    ) throws -> OriginRoutes {
        let defaults = try #require(UserDefaults(suiteName: "mobile-routed-ticket-\(UUID())"))
        defaults.set(try JSONEncoder().encode(RoutesTable(services: services)), forKey: OriginRoutes.tableKey)
        defaults.set(try JSONEncoder().encode(winners), forKey: OriginRoutes.winnersKey)
        return OriginRoutes(defaults: defaults)
    }

    private func view(_ session: MobileNativePlayerSession) -> MobileNativePlayerView {
        MobileNativePlayerView(
            session: session, releaseSources: [], isChoosingRelease: false, isLoadingReleases: false,
            sourceNotice: nil, handoffFailure: nil, onClose: {}, onChangeSource: {}, onRetrySource: {},
            onSelectRelease: { _ in }, onCancelRelease: {}
        )
    }

    @Test("a source that never shows a frame or moves fails visibly instead of sitting black at 0:00")
    func neverStartedSourceFailsVisibly() async throws {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let choice = source("never-starts", "Never starts")
        let first = StreamCandidate(id: choice.id, origin: .addon, url: URL(string: "https://media.example/a.mkv")!,
                                    title: choice.label, container: .mkv)
        let sibling = StreamCandidate(id: "starts", origin: .addon, url: URL(string: "https://media.example/b.mkv")!,
                                      title: "Starts", container: .mkv)
        let clock = Mutex(ContinuousClock.now)
        func player(_ candidates: [StreamCandidate], backend: HandoffPlaybackBackend) -> MobileNativePlayerSession {
            MobileNativePlayerSession(
                plan: MobilePlaybackPlan(choice: choice, candidates: candidates.map { .init(stream: $0) }),
                item: item(type: .movie), episode: nil, startAt: 0,
                state: command.state, library: library,
                context: MobileContentContext(state: command.state, library: library),
                session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
                preferences: preferences,
                backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
                persistProgressReceipt: { _ in false }, now: { clock.withLock { $0 } }
            )
        }

        // The engine reports `.playing` at 0:00 with no frame and a still playhead, as on the iPhone.
        let alone = HandoffPlaybackBackend(initialProgress: .init(time: 0, duration: 0))
        let lonePlayer = player([first], backend: alone)
        try await alone.waitUntilPlaying()
        #expect(!lonePlayer.hasStarted)
        #expect(view(lonePlayer).showsOpening, "an engine `.playing` at 0:00 with nothing drawn still reads as opening")
        clock.withLock { $0 = $0.advanced(by: mobileStartTimeout * 4) }
        try await waitForPlaybackState("a visible never-started failure", observed: { lonePlayer.waitDescription },
                                       until: { lonePlayer.phase != .playing })
        #expect(lonePlayer.phase == .failed(PlaybackSession.EndReason.didNotStart.message))
        #expect(!view(lonePlayer).showsOpening, "the failure card replaces the spinner")
        lonePlayer.stopWithoutSaving()

        let stuck = HandoffPlaybackBackend(initialProgress: .init(time: 0, duration: 0))
        let ladder = player([first, sibling], backend: stuck)
        try await stuck.waitUntilPlaying()
        clock.withLock { $0 = $0.advanced(by: mobileStartTimeout * 2) }
        try await waitForPlaybackState("the ready sibling to open", observed: { "\(stuck.loadedURLs)" },
                                       until: { stuck.loadedURLs == [first.url, sibling.url] })
        stuck.advance(to: 1, duration: 5_400)
        stuck.advance(to: 2, duration: 5_400)
        try await waitForPlaybackState("the sibling to start", observed: { ladder.waitDescription },
                                       until: { ladder.hasStarted })
        #expect(!view(ladder).showsOpening)
        clock.withLock { $0 = $0.advanced(by: mobileStartTimeout * 10) }
        #expect(!ladder.neverStarted(state: .playing), "a started source is never judged by the start timeout")
        #expect(ladder.phase == .playing)
        #expect(stuck.loadedURLs == [first.url, sibling.url])
        ladder.stopWithoutSaving()
    }

    /// One hung-open scenario: a first candidate whose open never returns, a sibling that starts, and a controlled
    /// clock. Model level: the simulator has no hardware decoder and cannot drive the real native open path.
    private struct HungOpen {
        let first = StreamCandidate(id: "hangs", origin: .addon, url: URL(string: "https://media.example/a.mkv")!,
                                    title: "Hangs", container: .mkv)
        let sibling = StreamCandidate(id: "starts", origin: .addon, url: URL(string: "https://media.example/b.mkv")!,
                                      title: "Starts", container: .mkv)
        let player: @MainActor ([StreamCandidate], HandoffPlaybackBackend) -> MobileNativePlayerSession
        /// Moves the players' clock forward by this many start timeouts.
        let advance: @Sendable (Int) -> Void
    }

    private func hungOpen() async throws -> HungOpen {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let choice = source("hangs", "Hangs")
        let clock = Mutex(ContinuousClock.now)
        return HungOpen(player: { candidates, backend in
            MobileNativePlayerSession(
                plan: MobilePlaybackPlan(choice: choice, candidates: candidates.map { .init(stream: $0) }),
                item: item(type: .movie), episode: nil, startAt: 0,
                state: command.state, library: library,
                context: MobileContentContext(state: command.state, library: library),
                session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
                preferences: preferences,
                backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
                persistProgressReceipt: { _ in false }, now: { clock.withLock { $0 } }
            )
        }, advance: { multiple in
            clock.withLock { $0 = $0.advanced(by: mobileStartTimeout * multiple) }
        })
    }

    @Test("an open that never returns is bounded by the start timeout, failing visibly when it is the only release")
    func hungOpenIsBoundedByTheStartTimeout() async throws {
        let scenario = try await hungOpen()
        let first = scenario.first
        let alone = HandoffPlaybackBackend(hangingLoads: 1)
        let lonePlayer = scenario.player([first], alone)
        try await waitForPlaybackState("the open to begin", observed: { "\(alone.loadCount)" },
                                       until: { alone.loadCount == 1 })
        #expect(lonePlayer.phase == .preparing)
        scenario.advance(4)
        try await waitForPlaybackState("a visible failure for the hung open", observed: { lonePlayer.waitDescription },
                                       until: { lonePlayer.phase != .preparing })
        #expect(lonePlayer.phase == .failed(PlaybackSession.EndReason.didNotStart.message))
        // The ticket finally answers after the failure card is up: the abandoned open must not resume playback.
        alone.releaseHungLoad(returning: true)
        for _ in 0..<50 { await Task.yield() }
        #expect(lonePlayer.phase == .failed(PlaybackSession.EndReason.didNotStart.message))
        #expect(alone.playCount == 0, "a superseded open never plays")
        lonePlayer.stopWithoutSaving()
    }

    @Test("an open that never returns falls back to a ready sibling, and its late answer cannot take over")
    func hungOpenFallsBackToSibling() async throws {
        let scenario = try await hungOpen()
        let (first, sibling) = (scenario.first, scenario.sibling)
        let stuck = HandoffPlaybackBackend(hangingLoads: 1)
        stuck.stopReleasesHungLoad = false
        let ladder = scenario.player([first, sibling], stuck)
        try await waitForPlaybackState("the open to begin", observed: { "\(stuck.loadCount)" },
                                       until: { stuck.loadCount == 1 })
        scenario.advance(2)
        try await waitForPlaybackState("the ready sibling to open", observed: { "\(stuck.loadedURLs)" },
                                       until: { stuck.loadedURLs == [first.url, sibling.url] })
        try await stuck.waitUntilPlaying()
        let playsBeforeRelease = stuck.playCount
        // The first ticket answers late; the sibling stays the candidate, with no second open or fallback.
        stuck.releaseHungLoad(returning: true)
        for _ in 0..<50 { await Task.yield() }
        #expect(stuck.loadedURLs == [first.url, sibling.url])
        #expect(stuck.playCount == playsBeforeRelease, "a superseded open never plays")
        #expect(ladder.phase == .playing)
        ladder.stopWithoutSaving()
    }

    /// A release that has started playing at 10:00 and then freezes, a ready sibling behind it, and a controlled
    /// clock. Model level: the simulator has no hardware decoder and cannot drive the real engine through a stall.
    private struct MidPlaybackStall {
        let first: StreamCandidate
        let sibling: StreamCandidate
        let identity: String
        let backend: HandoffPlaybackBackend
        let player: MobileNativePlayerSession
        /// Moves the player's clock forward.
        let advance: @Sendable (Duration) -> Void
    }

    private func midPlaybackStall(playedFrom start: TimeInterval = 600,
                                  playedFor seconds: TimeInterval = 60) async throws -> MidPlaybackStall {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let choice = source("freezes", "Freezes")
        let first = StreamCandidate(id: choice.id, origin: .addon, url: URL(string: "https://media.example/a.mkv")!,
                                    title: choice.label, container: .mkv)
        let sibling = StreamCandidate(id: "plays", origin: .addon, url: URL(string: "https://media.example/b.mkv")!,
                                      title: "Plays", container: .mkv)
        let clock = Mutex(ContinuousClock.now)
        let identity = "stall-fixture-\(UUID().uuidString)"
        let backend = HandoffPlaybackBackend(initialProgress: .init(time: start, duration: 5_400))
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: [.init(stream: first, identity: identity),
                                                                  .init(stream: sibling)]),
            item: item(type: .movie), episode: nil, startAt: start,
            state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: preferences,
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistProgressReceipt: { _ in false }, now: { clock.withLock { $0 } }
        )
        try await backend.waitUntilPlaying()
        backend.advance(to: start + 1, duration: 5_400)
        backend.advance(to: start + seconds, duration: 5_400)
        try await waitForPlaybackState("the release to start", observed: { player.waitDescription },
                                       until: { player.hasStarted })
        // The player stamps the stall clock when it consumes a progress tick, so the last tick must have been
        // consumed before the test clock moves, or the stamp lands after the advance and nothing is frozen.
        try await waitForPlaybackState("the last progress tick", observed: { "\(player.progress.time)" },
                                       until: { player.progress.time == start + seconds })
        return MidPlaybackStall(first: first, sibling: sibling, identity: identity, backend: backend, player: player,
                                advance: { by in clock.withLock { $0 = $0.advanced(by: by) } })
    }

    /// Freezes the picture for another minute and waits until reload `number` has been asked for and the player
    /// has finished it. A finished reload re-anchors the player's stall clock at the clock's then-current time, so
    /// advancing before that would be re-anchored away and the next step would never come due.
    private func waitForStallReload(_ number: Int, in scenario: MidPlaybackStall) async throws {
        scenario.advance(.seconds(61))
        try await waitForPlaybackState("reload \(number)",
                                       observed: { "\(scenario.backend.resyncCount) asked, "
                                           + "\(scenario.player.finishedStallReloads) finished" },
                                       until: { scenario.player.finishedStallReloads == number })
        #expect(scenario.backend.resyncCount == number)
    }

    @Test("a release that freezes mid-playback is reloaded in place twice, then moved once to the next at the playhead")
    func midPlaybackStallReloadsThenSwitches() async throws {
        let scenario = try await midPlaybackStall()
        let backend = scenario.backend
        // One ready release behind it and nothing measured: a minute's patience, doubled for the one alternative.
        for reloads in 1...2 {
            try await waitForStallReload(reloads, in: scenario)
            #expect(backend.loadedURLs == [scenario.first.url], "a reload keeps the release")
        }
        scenario.advance(.seconds(61))
        try await waitForPlaybackState("the switch to the sibling", observed: { "\(backend.loadedURLs)" },
                                       until: { backend.loadedURLs == [scenario.first.url, scenario.sibling.url] })
        #expect(backend.loadedStartAt == 660, "the next release resumes where the frozen one stood")
        #expect(scenario.player.isSwitchingRelease)
        #expect(!StalledSourceStore.contains(scenario.identity), "a release that played a minute is not marked")
        scenario.player.stopWithoutSaving()
    }

    @Test("a release that froze before getting anywhere is remembered as stalled when it is left")
    func midPlaybackStallMarksANeverPlayedRelease() async throws {
        let scenario = try await midPlaybackStall(playedFrom: 0, playedFor: 2)
        defer { StalledSourceStore.forget(scenario.identity) }
        let backend = scenario.backend
        for reloads in 1...2 { try await waitForStallReload(reloads, in: scenario) }
        scenario.advance(.seconds(61))
        try await waitForPlaybackState("the switch to the sibling", observed: { "\(backend.loadedURLs)" },
                                       until: { backend.loadedURLs.count == 2 })
        #expect(StalledSourceStore.contains(scenario.identity), "no frame and two seconds in: it never played")
        scenario.player.stopWithoutSaving()
    }

    @Test("a pause is never a stall, however long it lasts")
    func pauseIsNotAMidPlaybackStall() async throws {
        let scenario = try await midPlaybackStall()
        let (backend, player) = (scenario.backend, scenario.player)
        player.togglePlayback()
        #expect(player.phase == .paused)
        scenario.advance(.seconds(3_600))
        try await Task.sleep(for: .milliseconds(1_200))   // three monitor ticks while paused
        player.togglePlayback()
        #expect(player.phase == .playing)
        try await Task.sleep(for: .milliseconds(1_200))   // three monitor ticks after resuming
        #expect(backend.resyncCount == 0, "an hour paused is not an hour frozen")
        #expect(backend.loadedURLs == [scenario.first.url])
        player.stopWithoutSaving()
    }

    @Test("a startup that delivers less than the release's bitrate is remembered; one that keeps up is not")
    func startupDeliveryShortfallIsRecorded() async throws {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let choice = source("4k", "2160p DV")
        let stream = StreamCandidate(id: choice.id, origin: .addon, url: URL(string: "https://media.example/4k.mkv")!,
                                     title: choice.label, container: .mkv)
        let clock = Mutex(ContinuousClock.now)
        let bytes = Mutex<Int64>(0)
        let recorded = Mutex<[Double]>([])
        func player(size: Int, backend: HandoffPlaybackBackend) -> MobileNativePlayerSession {
            MobileNativePlayerSession(
                plan: MobilePlaybackPlan(choice: choice, candidates: [.init(stream: stream, sizeBytes: size)]),
                item: item(type: .movie), episode: nil, startAt: 0, expectedRuntime: 3_480,
                state: command.state, library: library,
                context: MobileContentContext(state: command.state, library: library),
                session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
                preferences: preferences,
                backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend },
                                               sourceBytesProvider: { bytes.withLock { $0 } }),
                persistProgressReceipt: { _ in false }, now: { clock.withLock { $0 } },
                recordDeliveryRate: { mbps, _ in recorded.withLock { $0.append(mbps) } }
            )
        }

        // 10.25 GiB over 58 minutes needs ~25 Mbps; the origin sends 22.5 MB in the first 20 s, 9 Mbps.
        let slow = HandoffPlaybackBackend(initialProgress: .init(time: 0, duration: 0))
        let heavy = player(size: 11_005_853_696, backend: slow)
        try await slow.waitUntilPlaying()
        bytes.withLock { $0 = 22_500_000 }
        clock.withLock { $0 = $0.advanced(by: .seconds(20)) }
        try await waitForPlaybackState("the startup delivery to be judged", observed: { "\(recorded.withLock { $0 })" },
                                       until: { !recorded.withLock { $0 }.isEmpty })
        #expect(recorded.withLock { $0 } == [9])
        heavy.stopWithoutSaving()

        // The same 9 Mbps for a 2 GB 1080p (~4.6 Mbps): the link kept up, which says nothing about its capacity.
        recorded.withLock { $0 = [] }
        bytes.withLock { $0 = 0 }
        let steady = HandoffPlaybackBackend(initialProgress: .init(time: 0, duration: 0))
        let light = player(size: 2_000_000_000, backend: steady)
        try await steady.waitUntilPlaying()
        bytes.withLock { $0 = 22_500_000 }
        clock.withLock { $0 = $0.advanced(by: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(1_200)) // three monitor ticks past the window
        #expect(recorded.withLock { $0 }.isEmpty)
        light.stopWithoutSaving()
    }

    @Test("Play skips a top release the measured rate cannot carry; the picker order is untouched")
    func automaticChoiceFitsTheMeasuredRate() {
        let gib = 1_073_741_824
        let sources = [
            MobilePlaybackSource(id: "4k", label: "2160p", facts: .init(sizeBytes: 10 * gib, readiness: .ready)),
            MobilePlaybackSource(id: "4k-light", label: "2160p", facts: .init(sizeBytes: 6 * gib, readiness: .ready)),
            MobilePlaybackSource(id: "1080p", label: "1080p", facts: .init(sizeBytes: 3 * gib, readiness: .ready)),
        ]
        #expect(MobileNativePlaybackCoordinator.automaticChoice(sources, runtime: 3_480, ceilingMbps: 9)?.id == "1080p")
        #expect(MobileNativePlaybackCoordinator.automaticChoice(sources, runtime: 3_480, ceilingMbps: nil)?.id == "4k")
        #expect(MobileNativePlaybackCoordinator.automaticChoice(sources, runtime: 3_480, ceilingMbps: 80)?.id == "4k")
    }

    @Test("automatic Play ignores source-presentation rows without an explicit play action")
    func automaticChoiceRequiresPlayActionForPresentedSources() {
        let sources = [
            MobilePlaybackSource(
                id: "prepare", label: "Prepare", primaryAction: .prepare, usesSourcePresentation: true
            ),
            MobilePlaybackSource(
                id: "ready", label: "Ready", primaryAction: .play, usesSourcePresentation: true
            ),
        ]

        #expect(MobileNativePlaybackCoordinator.automaticChoice(
            sources, runtime: nil, ceilingMbps: nil
        )?.id == "ready")
    }

    /// The owner's rule: the list keeps its ranking, and only Play resumes on the release last played.
    @Test("Play resumes a movie on its last-played release, which keeps its ranked place in the list")
    func automaticChoiceResumesTheLastPlayedRelease() {
        let sources = [
            MobilePlaybackSource(id: "release-0", label: "2160p"),
            MobilePlaybackSource(id: "release-1", label: "1080p", lastPlayed: true),
        ]
        #expect(MobileNativePlaybackCoordinator.automaticChoice(sources, runtime: 3_480, ceilingMbps: nil)?.id
                == "release-1")
    }

    @Test("a failed last-played release falls back from the top of the list; a ranked pick walks forward")
    func lastPlayedFallbackStartsAtTheTop() {
        let sources = [
            MobilePlaybackSource(id: "release-0", label: "2160p"),
            MobilePlaybackSource(id: "release-1", label: "1080p"),
            MobilePlaybackSource(id: "release-2", label: "720p", lastPlayed: true),
            MobilePlaybackSource(id: "release-3", label: "480p"),
        ]
        #expect(MobileAddonCapabilityBridge.fallbackOrder(sources, startingAt: 2).map(\.id)
                == ["release-2", "release-0", "release-1", "release-3"])
        #expect(MobileAddonCapabilityBridge.fallbackOrder(sources, startingAt: 1).map(\.id)
                == ["release-1", "release-2", "release-3"])
    }

    @Test("a failed direct source falls back to the next candidate", .timeLimit(.minutes(1)))
    func directSourceRefusalFallsBackToNextCandidate() async throws {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let choice = source("first", "First")
        let crafted = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://ordinary.example/p/crafted")!,
            title: choice.label, container: .mkv
        )
        let sibling = StreamCandidate(
            id: "sibling", origin: .addon, url: URL(string: "https://ordinary.example/media.mkv")!,
            title: "Sibling", container: .mkv
        )
        let ordinaryBackend = HandoffPlaybackBackend(
            loadResults: [false, true], reportedFailure: PlaybackFailure(kind: "sourceRefused", code: 403)
        )
        let ordinaryPlayer = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: [
                .init(stream: crafted), .init(stream: sibling),
            ]),
            item: item(type: .movie), episode: nil, startAt: 0,
            state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: preferences,
            backend: MobilePlaybackBackend(
                implementation: ordinaryBackend, replacementFactory: { _ in ordinaryBackend }
            ),
            persistProgressReceipt: { _ in false }
        )
        try await ordinaryBackend.waitUntilPlaying()
        #expect(ordinaryBackend.loadedURLs == [crafted.url, sibling.url])
        ordinaryPlayer.stopWithoutSaving()
    }

    /// Every household control sync re-projects the add-ons and advances their revision even when nothing changed
    /// — the live-playback poll, the sync a progress write schedules, a return to the foreground. That once closed
    /// the player with no explanation the moment a release started. A real profile change still stops it, behind
    /// its "Profile changed" card rather than by vanishing.
    @Test("a household sync keeps the player; a profile change stops it with a notice", .timeLimit(.minutes(1)))
    func householdSyncKeepsPlayer() async throws {
        let command = try await MobileCommandFixture.open()
        defer { command.close() }
        let state = command.state
        let paired = try #require(state.pairedLibrarySession)
        let library = try #require(paired.library)
        let choice = source("sync-kept", "Sync kept")
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://example.invalid/kept.mkv")!,
            title: choice.label, container: .mkv
        )
        let implementation = HandoffPlaybackBackend(initialProgress: .init(time: 0, duration: 0))
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidate: candidate),
            item: MediaItem(identifier: MediaIdentifier(799_000_004, .movie), title: "Sync kept",
                            overview: "", posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil),
            episode: nil, startAt: 0, state: state, library: library,
            context: MobileContentContext(state: state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: try #require(paired.playbackPreferences),
            backend: MobilePlaybackBackend(implementation: implementation, replacementFactory: { _ in implementation }),
            persistProgressReceipt: { _ in true }
        )
        state.nativePlayback.player = player
        try await implementation.waitUntilPlaying()

        let addonRevision = paired.addonRevision
        await paired.synchronize()
        #expect(paired.addonRevision == addonRevision, "a sync that reconciles the same add-ons keeps the revision")
        #expect(state.nativePlayback.player === player, "a sync must not close the player")
        #expect(player.phase == .playing)
        #expect(player.retainsPlaybackAuthority)

        #expect(await selectPairedProfile(MobileCommandFixture.otherKid, in: paired) == .activated)
        let deadline = ContinuousClock.now + .seconds(10)
        while player.phase != .authorityLost, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(player.phase == .authorityLost, "a lost profile shows its notice")
        #expect(state.nativePlayback.player === player, "the player stays until the viewer closes it")
        state.nativePlayback.dismissPlayer()
    }

    /// An iPad away from home: a title is playing, the app returns from the background and its library pull times
    /// out (-1001). That pass once closed the profile, so the player stopped with "Profile changed", and the next
    /// pass reopened the same profile as a new library the stopped player could never rejoin.
    @Test("a timed-out library pull keeps the player and its profile", .timeLimit(.minutes(1)))
    func timedOutPullKeepsPlayer() async throws {
        let command = try await MobileCommandFixture.open()
        defer { command.close() }
        let state = command.state
        let paired = try #require(state.pairedLibrarySession)
        let library = try #require(paired.library)
        let profile = try #require(paired.activeProfile)
        let choice = source("timed-out", "Timed out")
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://example.invalid/away.mkv")!,
            title: choice.label, container: .mkv
        )
        let implementation = HandoffPlaybackBackend(initialProgress: .init(time: 0, duration: 0))
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidate: candidate),
            item: MediaItem(identifier: MediaIdentifier(799_000_005, .movie), title: "Away",
                            overview: "", posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil),
            episode: nil, startAt: 0, state: state, library: library,
            context: MobileContentContext(state: state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: try #require(paired.playbackPreferences),
            backend: MobilePlaybackBackend(implementation: implementation, replacementFactory: { _ in implementation }),
            persistProgressReceipt: { _ in true }
        )
        state.nativePlayback.player = player
        try await implementation.waitUntilPlaying()

        await command.edge.timeOutChanges(true)
        await paired.synchronize()
        await paired.synchronize()
        // The authority-change notice settles on a later main-actor turn; give it one before looking.
        try await Task.sleep(for: .milliseconds(100))
        #expect(paired.library === library, "a timed-out pull must not close the profile")
        #expect(paired.activeProfile == profile)
        #expect(player.phase == .playing, "a timed-out pull is not a profile change")
        #expect(player.retainsPlaybackAuthority)

        await command.edge.timeOutChanges(false)
        await paired.synchronize()
        try await Task.sleep(for: .milliseconds(100))
        #expect(paired.library === library, "the recovered pass keeps the same profile's library")
        #expect(player.phase == .playing)
        #expect(player.retainsPlaybackAuthority)
        #expect(state.nativePlayback.player === player)
        state.nativePlayback.dismissPlayer()
    }

    @Test("ready first playback and replacement register only the current SharePlay player",
          .timeLimit(.minutes(1)))
    func sharePlayPlayerReplacementOwnership() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
            let backends = HandoffBackendFactory(initialProgress: .init(time: 0, duration: 0))
            let sharePlay = MobileSharePlayRecorder()
            let coordinator = MobileNativePlaybackCoordinator(
                backendFactory: backends.make, sharePlay: sharePlay
            )

            await coordinator.begin(
                item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
                state: fixture.state, library: fixture.library, context: fixture.context
            )
            await coordinator.choose(resolver.choice)
            try await backends.values[0].waitUntilPlaying()
            #expect(sharePlay.follows.count == 1)
            #expect(sharePlay.registrations.map(\.follow) == sharePlay.follows)

            backends.values[0].finishNaturally(publishesProgress: false)
            try await resolver.waitForResolveCount(2)
            try await backends.waitForCount(2)
            try await backends.values[1].waitUntilPlaying()

            #expect(sharePlay.follows.count == 2)
            #expect(sharePlay.registrations.map(\.follow) == sharePlay.follows)
            #expect(sharePlay.registrations[0].player != sharePlay.registrations[1].player)
            #expect(sharePlay.cancelled.contains(sharePlay.follows[0]))
            #expect(!sharePlay.cancelled.contains(sharePlay.follows[1]),
                    "retiring A must not stop the replacement's coordination")
            await settle(coordinator)
        }
    }
    @Test("den-edge metadata cache hits are concurrent rather than start-paced")
    func edgeMetadataIsUnpaced() {
        #expect(MobileDiscoveryClients.metadataStartInterval == nil)
    }

    @Test("playback audio session does not pass the play-and-record-only AirPlay option")
    func playbackAudioSessionOptions() {
        #expect(MobileNativePlayerSession.audioSessionCategoryOptions.isEmpty)
    }

    // Retirement runs on a utility-QoS queue and then hops to the main actor, so how long it takes depends on the
    // machine's load: these tests wait up to 30 s for it to finish, not for a fixed number of polls.
    // A 100 × 2 ms budget failed under a concurrent xcodebuild with the detach done and the main-actor hop pending.
    @Test("dismissal detaches off-main and cannot stop a rapid replacement", .timeLimit(.minutes(1)))
    func asynchronousOwnedRetirement() async throws {
        let queue = MobilePlayerRetirementQueue(delay: 0)
        let old = UUID()
        let replacement = UUID()
        let retired = MobileRetirementRecorder()

        queue.retire(id: old, detach: {
            #expect(!Thread.isMainThread, "the AVPlayer item barrier must not execute on main")
        }, finalize: { retired.values.append(old) })
        #expect(retired.values.isEmpty, "retirement must not execute in the dismissal call stack")
        queue.retire(id: replacement, detach: {
            #expect(!Thread.isMainThread)
        }, finalize: { retired.values.append(replacement) })
        // A duplicate close/onDisappear for the old presentation must not stop it twice.
        queue.retire(id: old, detach: { Issue.record("duplicate detach") },
                     finalize: { retired.values.append(old) })

        try await waitForPlaybackState(
            "both retirements to finish", timeout: .seconds(30),
            observed: { "old=\(queue.isPending(old)), replacement=\(queue.isPending(replacement))" },
            until: { !queue.isPending(old) && !queue.isPending(replacement) }
        )
        #expect(!queue.isPending(old) && !queue.isPending(replacement))
        #expect(retired.values.filter { $0 == old }.count == 1)
        #expect(retired.values.filter { $0 == replacement }.count == 1,
                "an older retirement token must not consume or cancel its replacement")
    }

    @Test("a real retired AVPlayer detaches off-main without touching a replacement player", .timeLimit(.minutes(1)))
    func realAVPlayerRetirementIsolation() async throws {
        let retiredAV = AVPlayerBackend()
        let replacementAV = AVPlayerBackend()
        let retiredBackend = MobilePlaybackBackend(implementation: retiredAV)
        _ = MobilePlaybackBackend(implementation: replacementAV)
        let retiredItem = AVPlayerItem(url: URL(string: "https://media.example/old.mp4")!)
        let replacementItem = AVPlayerItem(url: URL(string: "https://media.example/new.mp4")!)
        retiredAV.player.replaceCurrentItem(with: retiredItem)
        replacementAV.player.replaceCurrentItem(with: replacementItem)
        let plan = retiredBackend.retirementPlan()
        let queue = MobilePlayerRetirementQueue(delay: 0)
        let id = UUID()

        queue.retire(id: id, detach: plan.detach, finalize: plan.finalize)
        try await waitForPlaybackState(
            "the retirement to finish", timeout: .seconds(30),
            observed: { "pending=\(queue.isPending(id))" }, until: { !queue.isPending(id) }
        )

        #expect(!queue.isPending(id))
        #expect(retiredAV.player.currentItem == nil)
        #expect(replacementAV.player.currentItem === replacementItem,
                "a retired session owns neither the replacement AVPlayer nor its item")
    }

    @Test("captured final progress releases playback resources before persistence completes")
    func finalReceiptDoesNotHoldPlaybackResources() async throws {
        let recorder = MobileRetirementRecorder()
        let gate = MobileSaveGate()
        let finishing = Task { @MainActor in
            await MobilePlaybackFinalizer.finish(retire: {
                recorder.events.append("retire")
            }, save: {
                recorder.events.append("save-start")
                await gate.hold()
                recorder.events.append("save-complete")
                return true
            })
        }
        try await gate.waitUntilEntered()
        #expect(recorder.events == ["retire", "save-start"])
        await gate.release()
        #expect(await finishing.value)
        #expect(recorder.events == ["retire", "save-start", "save-complete"])
    }

    @Test("an old audio lease cannot deactivate a rapid replacement")
    func audioOwnershipRapidReopen() {
        let recorder = MobileRetirementRecorder()
        let ownership = MobileAudioSessionOwnership(
            activate: { recorder.events.append("activate") },
            deactivate: { recorder.events.append("deactivate") }
        )
        let old = ownership.acquire()
        let replacement = ownership.acquire()
        ownership.release(old)
        #expect(recorder.events == ["activate"],
                "releasing the old player must leave the replacement's shared audio session active")
        ownership.release(replacement)
        #expect(recorder.events == ["activate", "deactivate"])
    }

    @Test("Now Playing ignores steady ticks but publishes seeks, pauses and replacement sessions")
    func nowPlayingPublicationCadence() {
        let session = UUID()
        let start = Date(timeIntervalSince1970: 100)
        let first = MobileNowPlayingPublication(
            sessionID: session, elapsed: 10, duration: 1_000, isPlaying: true, at: start
        )
        #expect(first.shouldPublish(after: nil))
        #expect(!MobileNowPlayingPublication(
            sessionID: session, elapsed: 10.25, duration: 1_000, isPlaying: true,
            at: start.addingTimeInterval(0.25)
        ).shouldPublish(after: first))
        #expect(MobileNowPlayingPublication(
            sessionID: session, elapsed: 90, duration: 1_000, isPlaying: true,
            at: start.addingTimeInterval(0.5)
        ).shouldPublish(after: first))
        #expect(MobileNowPlayingPublication(
            sessionID: session, elapsed: 10.5, duration: 1_000, isPlaying: false,
            at: start.addingTimeInterval(0.5)
        ).shouldPublish(after: first))
        #expect(MobileNowPlayingPublication(
            sessionID: UUID(), elapsed: 10.25, duration: 1_000, isPlaying: true,
            at: start.addingTimeInterval(0.25)
        ).shouldPublish(after: first))
    }

    @Test("series requests require exact episode coordinates")
    func exactEpisodeRequest() {
        let series = item(type: .tv)
        let backgroundRequest = MobilePlaybackSourceRequest(item: series, episode: nil)
        #expect(!backgroundRequest.hasExactCoordinates)
        #expect(!backgroundRequest.earlyAnswer,
                "availability, downloads and background admission must wait for full coverage")
        #expect(MobilePlaybackSourceRequest(
            item: series, episode: EpisodeCoord(season: 2, episode: 3)
        ).hasExactCoordinates)
        #expect(MobilePlaybackSourceRequest(item: item(type: .movie), episode: nil).hasExactCoordinates)
    }

    @Test("mobile source presentation preserves server order while carrying language context")
    func languageAwareSourceOrder() {
        let request = MobilePlaybackSourceRequest(
            item: item(type: .movie, originalLanguage: "sv"), episode: nil
        ).authorized(preferredAudioLanguage: "it")
        let englishDub = rankedStream("English dub", language: "en")
        let preferredDub = rankedStream("Italian", language: "it")

        #expect(request.originalLanguage == "sv")
        #expect(request.preferredAudioLanguage == "it")
        #expect(MobileAddonCapabilityBridge.pickOrder(
            [englishDub, preferredDub], for: request, dead: []
        ).map(\.stream.title) == ["English dub", "Italian"])
    }

    @Test("automatic Play and a later picker tap keep their exact opaque Hearth source")
    func selectedHearthSourceSurvivesBothPlanBoundaries() async throws {
        let http = MobileHearthSelectionHTTP()
        let approvals = PairedAddonApprovalStore(secure: InMemorySecureStore())
        await approvals.reconcile(Set([MobileHearthSelectionHTTP.manifest.absoluteString]))
        let bridge = MobileAddonCapabilityBridge(
            approvals: approvals, http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let request = MobilePlaybackSourceRequest(
            item: item(type: .movie, originalLanguage: "en"), episode: nil,
            automaticSelection: true
        )
        let batch = try #require(await bridge.resolve(
            request, idSource: MobileFreshIDSource(),
            authorizedManifests: [MobileHearthSelectionHTTP.manifest]
        ))
        let automatic = try #require(MobileNativePlaybackCoordinator.automaticChoice(
            batch.choices, runtime: 3_600, ceilingMbps: nil
        ))
        let automaticPlan = try #require(await bridge.plan(from: batch, choiceID: automatic.id))
        #expect(automaticPlan.candidates.first?.hearthPlaybackSource?.sourceOptionID == "source-first")

        let tapped = try #require(batch.choices.last)
        let tappedPlan = try #require(bridge.plan(
            from: batch, choiceID: tapped.id,
            authorizedManifests: [MobileHearthSelectionHTTP.manifest]
        ))
        #expect(tappedPlan.candidates.first?.hearthPlaybackSource?.sourceOptionID == "source-second")
        #expect(tappedPlan.choice.id == tapped.id)
    }

    @Test("the Sources list keeps its ranking when a movie was last played from a lower release")
    func lastPlayedReleaseKeepsItsPlace() {
        let request = MobilePlaybackSourceRequest(item: item(type: .movie, originalLanguage: "en"), episode: nil)
        let top = rankedStream("Top", language: "en")
        let watched = rankedStream("Watched", language: "fr")
        MovieReleaseMemory.standard.record(DeadStreamStore.identity(watched), for: request.identifier)
        #expect(MobileAddonCapabilityBridge.pickOrder([top, watched], for: request, dead: [])
            .map(\.stream.title) == ["Top", "Watched"])
    }

    @Test("a release this device marked dead for the title is not offered again, as on tvOS")
    func deadReleaseDropped() {
        let request = MobilePlaybackSourceRequest(item: item(type: .movie), episode: nil)
        let dead = rankedStream("Dead", language: "en")
        let alive = rankedStream("Alive", language: "fr")
        let content = DeadStreamStore.contentKey(request.identifier, season: nil, episode: nil)
        #expect(MobileAddonCapabilityBridge.pickOrder(
            [dead, alive], for: request, dead: [DeadStreamStore.deadKey(content, dead)]
        ).map(\.stream.title) == ["Alive"])
    }

    @Test("the picker accepts only unique non-empty opaque display choices")
    func displaySourceGate() {
        let accepted = source("a", "4K")
        let duplicate = source("a", "Duplicate")
        let second = source("b", "1080p")
        let blankID = source("", "No identity")
        let blank = source("d", "  ")

        #expect(MobileNativePlaybackCoordinator.validSources(
            [accepted, duplicate, second, blankID, blank]
        ) == [accepted, second])
        #expect(Mirror(reflecting: accepted).children.compactMap(\.label).sorted()
                == [
                    "detail", "facts", "id", "label", "lastPlayed", "primaryAction",
                    "usesSourcePresentation"
                ])
    }

    @Test("a valid release without a title gets a safe display label")
    func sourceDisplayFallback() {
        #expect(MobileAddonCapabilityBridge.displayLabel(
            title: "  ", filename: "Movie.2026.mkv", detail: "4K · Blu-ray", index: 0
        ) == "Movie.2026.mkv")
        #expect(MobileAddonCapabilityBridge.displayLabel(
            title: "", filename: nil, detail: "1080p", index: 1
        ) == "1080p")
        #expect(MobileAddonCapabilityBridge.displayLabel(
            title: "", filename: nil, detail: nil, index: 2
        ) == "Source 3")
        #expect(MobileAddonCapabilityBridge.displayLabel(
            title: "https://user:secret@addon.example/install/token", filename: nil,
            detail: "4K · WEB-DL", index: 0
        ) == "4K · WEB-DL", "capability and credential URLs must never become picker labels")
    }

    @Test("the mobile route exposes structured release facts without exposing source capabilities")
    func safeStructuredReleaseFacts() async throws {
        let http = MobileFreshHTTP(plain: [.rich], fresh: [])
        let rig = try await localBridgeCoordinator(http: http)

        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context
        )

        let release = try #require(rig.coordinator.choices.first)
        #expect(release.facts.quality == ["4K", "WEB-DL", "HDR10+", "HEVC", "5.1"])
        #expect(release.facts.sizeBytes == 1_136_580_921)
        #expect(release.facts.packSizeBytes == 68_000_000_000)
        #expect(!String(reflecting: release).contains("secret"))
        #expect(!String(reflecting: release).contains("addon.example"))
    }

    @Test("production source seam fails closed")
    func unavailableResolver() async {
        let result = await UnavailableMobilePlaybackSourceResolver().resolve(
            MobilePlaybackSourceRequest(item: item(type: .movie), episode: nil)
        )
        guard case .unavailable(let message) = result else {
            Issue.record("default resolver must not manufacture sources")
            return
        }
        #expect(message.contains("household"))
    }

    @Test("local add-on capabilities stay opaque and reject insecure public installs")
    func localAddonStore() async throws {
        let secure = InMemorySecureStore()
        let store = MobileLocalAddonStore(secure: secure)
        let rejected = await store.install(
            "http://public.example/manifest.json", inspect: { _ in .ready }, isCurrent: { true }
        )
        let installed = await store.install(
            "http://192.168.1.20:3000/install/secret/manifest.json",
            inspect: { _ in .ready }, isCurrent: { true }
        )
        #expect(rejected == .invalidAddress)
        #expect(installed.isInstalled)
        let displayed = try #require(await store.displayed { _ in .ready })
        let addon = try #require(displayed.first)
        #expect(addon.host == "192.168.1.20")
        #expect(!String(reflecting: addon).contains("secret"))
        let removed = await store.remove(addon.id)
        let afterRemoval = await store.displayed { _ in .ready }
        #expect(removed)
        #expect(afterRemoval?.isEmpty == true)
    }

    @Test("external subtitle capability returns cues without exposing its URL")
    func externalSubtitleCapability() async throws {
        let http = SubtitleHTTPClient(body: Data("1\n00:00:01,000 --> 00:00:02,000\nHello".utf8))
        let subtitle = AddonSubtitle(
            id: "provider-id", url: try #require(URL(string: "https://subs.example/private/token.srt")),
            language: "eng"
        )
        let capability = MobileSubtitleCapability(subtitles: [subtitle], http: http)
        let cues = try #require(await capability.load("external-subtitle-0"))
        #expect(cues.first?.text == "Hello")
        #expect(await capability.load("provider-id") == nil)
        let display = MobileExternalSubtitle(id: "external-subtitle-0", language: "en", detail: nil)
        #expect(!String(reflecting: display).contains("token.srt"))
        #expect(MobileAddonCapabilityBridge.safeSubtitleDetail("Release.Name-GROUP") == "Release.Name-GROUP")
        #expect(MobileAddonCapabilityBridge.safeSubtitleDetail("https://subs.example/file?token=secret") == nil)
    }

    @Test("an authority change while resolving cannot publish releases")
    func staleAuthorityDuringResolve() async throws {
        let resolver = ControlledResolver()
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)

        let resolving = Task {
            await coordinator.begin(
                item: title, episode: nil, runtimeMinutes: 90, state: state,
                library: library, context: context
            )
        }
        try await resolver.waitUntilRequested()
        state.showPairing()
        await resolver.release(.sources([source("release", "1080p")]))
        await resolving.value

        #expect(coordinator.choices.isEmpty)
        guard case .failed(let message) = coordinator.phase else {
            Issue.record("stale resolution must fail closed")
            return
        }
        #expect(message.contains("profile"))
        #expect(state.availability.cachedVerdict(title.identifier) == nil,
                "the replacement profile's availability scope must not be healed by the held old resolve")
    }

    @Test("an add-on replacement during a held resolve cannot heal the replacement availability scope")
    func staleAddonAuthorityDuringResolve() async throws {
        let resolver = ControlledResolver()
        let state = MobileAppState(
            secure: InMemorySecureStore(), addonHTTP: MobileValidManifestHTTP(), playbackSources: resolver
        )
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)

        let resolving = Task {
            await coordinator.begin(
                item: title, episode: nil, runtimeMinutes: 90, state: state,
                library: library, context: context
            )
        }
        try await resolver.waitUntilRequested()
        try #require(await state.installLocalAddon(MobileFreshHTTP.manifest.absoluteString))
        await resolver.release(.sources([source("stale-release", "1080p")]))
        await resolving.value

        #expect(coordinator.choices.isEmpty)
        guard case .failed(let message) = coordinator.phase else {
            Issue.record("stale add-on resolution must fail closed")
            return
        }
        #expect(message.contains("source capability"))
        #expect(state.availability.cachedVerdict(title.identifier) == nil,
                "the replacement add-on scope must not be healed by the held old resolve")
    }

    @Test("dismissing the release browser cancels an in-flight resolve")
    func cancelResolve() async throws {
        let resolver = ControlledResolver()
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)

        let resolving = Task {
            await coordinator.begin(
                item: title, episode: nil, runtimeMinutes: 90, state: state,
                library: library, context: MobileContentContext(state: state, library: library)
            )
        }
        try await resolver.waitUntilRequested()
        coordinator.cancelChoosing()
        await resolver.release(.sources([source("late-release", "1080p")]))
        await resolving.value

        #expect(coordinator.phase == .idle)
        #expect(coordinator.choices.isEmpty)
    }

    @Test("retiring Detail cancels held automatic and manual source answers before publication")
    func detailRouteRetirementCancelsPendingSourceAnswers() async throws {
        for automaticallyChoose in [true, false] {
            let resolver = ControlledResolver()
            let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
            await state.start()
            state.continueLocally()
            let library = try #require(state.library)
            let coordinator = MobileNativePlaybackCoordinator()
            let title = item(type: .movie)
            let resolving = Task {
                await coordinator.begin(
                    item: title, episode: nil, runtimeMinutes: 90, state: state,
                    library: library, context: MobileContentContext(state: state, library: library),
                    automaticallyChoose: automaticallyChoose
                )
            }
            try await resolver.waitUntilRequested()

            coordinator.cancelPresentationRequest()
            await resolver.release(.sources([source("late-release", "1080p")]))
            await resolving.value

            #expect(coordinator.phase == .idle)
            #expect(coordinator.choices.isEmpty)
            #expect(coordinator.player == nil,
                    "a held answer from a retired Detail must not create a shell-owned player")
        }
    }

    @Test("limited and failed fresh checks retain the old picker until an admitted retry replaces it")
    func limitedRefreshRetainsPickerAndRecovers() async throws {
        let old = source("old", "Old 1080p")
        let replacement = source("new", "New 4K")
        let limited = "The source service is limiting new checks. Previous results are still shown; retry shortly."
        let resolver = SequenceResolver([
            .sources([old]), .limited(limited), .failed("The source check failed. Try again."),
            .sources([replacement]),
        ])
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context
        )
        #expect(coordinator.choices == [old])

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, fresh: true
        )
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.choices == [old])
        #expect(coordinator.sourceRefreshNotice == limited)
        #expect(MobileLocalization.string(limited, locale: Locale(identifier: "es"))
                == "El servicio de fuentes está limitando las búsquedas nuevas. Se siguen mostrando los resultados anteriores; vuelve a intentarlo en breve.")
        #expect(MobileLocalization.string("Checks the source service again", locale: Locale(identifier: "es"))
                == "Vuelve a consultar el servicio de fuentes")

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, fresh: true
        )
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.choices == [old])
        #expect(coordinator.sourceRefreshNotice == "The source check failed. Try again.")

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, fresh: true
        )
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.choices == [replacement])
        #expect(coordinator.sourceRefreshNotice == nil)
        let requests = await resolver.requests()
        #expect(requests.map(\.fresh) == [false, true, true, true])
        #expect(requests.allSatisfy { $0.earlyAnswer },
                "every interactive picker request should permit a useful early list")
        #expect(requests.allSatisfy { $0.authority == state.playbackSourceAuthority(for: context) })
    }

    @Test("cinema-only playback requires a separate explicit recovery request")
    func cinemaRecordingRecoveryIsExplicit() async throws {
        let release = source("cinema", "Cinema recording")
        let resolver = SequenceResolver([.onlyCinemaRecordings, .sources([release])])
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, automaticallyChoose: true
        )
        #expect(coordinator.cinemaRecoveryAvailable)
        #expect(coordinator.phase == .unavailable("Only cinema recordings so far — poor picture and sound."))
        #expect(state.availability.cachedState(title.identifier)?.unavailabilityReason == .onlyCinemaRecordings)

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, allowCinemaRecordings: true
        )
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.choices == [release])
        #expect(!coordinator.cinemaRecoveryAvailable)
        let requests = await resolver.requests()
        #expect(requests.map(\.allowCinemaRecordings) == [false, true])
    }

    @Test("a limited fresh check with a stale empty list shows Retry, not an authoritative empty")
    func limitedRefreshRetainsStaleEmpty() async throws {
        let resolver = ImmediateResolver(result: .limited("Back off and retry."))
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let coordinator = MobileNativePlaybackCoordinator()

        await coordinator.begin(
            item: item(type: .movie), episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: MobileContentContext(state: state, library: library), fresh: true
        )

        #expect(coordinator.phase == .choosing)
        #expect(coordinator.choices.isEmpty)
        #expect(coordinator.sourceRefreshNotice == "Back off and retry.")
    }

    @Test("manual and automatic unknown and unsupported checks retain their existing notice semantics")
    // swiftlint:disable:next function_body_length
    func unknownUnsupportedAndPartialRetry() async throws {
        let release = source("release", "4K")
        let caveat = StreamListCaveat(
            staleSince: Date(timeIntervalSince1970: 1_000), unansweredSources: 2, lateSources: 1
        )
        let resolver = SequenceResolver([
            .unknown(SourcesNotice.unknown),
            .unsupported(SourcesNotice.unsupported),
            .unknown(SourcesNotice.unknown),
            .unsupported(SourcesNotice.unsupported),
            .sources([release], caveat: caveat),
        ])
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context
        )
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.sourceNotice == .unknown(SourcesNotice.unknown))

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, fresh: true
        )
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.sourceNotice == .unsupported(SourcesNotice.unsupported))

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, automaticallyChoose: true
        )
        #expect(coordinator.phase == .failed(SourcesNotice.unknown))
        #expect(coordinator.sourceNotice == .unknown(SourcesNotice.unknown))

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, automaticallyChoose: true
        )
        #expect(coordinator.phase == .unavailable(SourcesNotice.unsupported))
        #expect(coordinator.sourceNotice == .unsupported(SourcesNotice.unsupported))

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context, fresh: true
        )
        #expect(coordinator.choices == [release])
        #expect(coordinator.sourceNotice == .coverage(caveat))
        let requests = await resolver.requests()
        #expect(requests.count == 5, "each visible attempt performs exactly one source resolution")
        #expect(requests.map(\.fresh) == [false, true, false, false, true])
        #expect(requests.allSatisfy { $0.earlyAnswer })
    }

    @Test("real local bridge distinguishes admitted empty, failure, and limited refreshes",
          .timeLimit(.minutes(1)))
    func realBridgeFreshVerdictsReachCoordinator() async throws {
        let http = MobileFreshHTTP(
            plain: [.streams("Old 1080p"), .empty, .streams("Old 1080p")],
            fresh: [.empty, .failure, .limited]
        )
        let rig = try await localBridgeCoordinator(http: http)

        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context
        )
        #expect(rig.coordinator.choices.map(\.label) == ["Old 1080p"])

        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context, fresh: true
        )
        #expect(rig.coordinator.phase == .choosing)
        #expect(rig.coordinator.choices.isEmpty, "an admitted confirmed empty replaces stale releases")
        #expect(rig.coordinator.sourceRefreshNotice == nil, "the authoritative empty uses the picker empty state")
        try await http.waitForPlainRequests(2)

        // Re-establish a prior list, then prove transport uncertainty and limited admission retain it independently.
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context
        )
        #expect(rig.coordinator.choices.map(\.label) == ["Old 1080p"])
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context, fresh: true
        )
        #expect(rig.coordinator.choices.map(\.label) == ["Old 1080p"])
        #expect(rig.coordinator.sourceRefreshNotice == SourcesNotice.unknown,
                "an add-on transport failure is undetermined, not a claim that the title has no sources")
        #expect(MobileLocalization.string(
            SourcesNotice.unknown, locale: Locale(identifier: "es")
        ) == "La disponibilidad de las fuentes es desconocida porque la consulta no terminó. Inténtalo de nuevo.")
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context, fresh: true
        )
        #expect(rig.coordinator.choices.map(\.label) == ["Old 1080p"])
        #expect(rig.coordinator.sourceRefreshNotice?.contains("limiting") == true)

        let counts = await http.counts()
        #expect(counts.fresh == 3)
        #expect(counts.plain == 3, "initial + admitted-empty warm + replacement; failure/limited never warm")
        #expect(counts.early == 5, "viewer requests ask early; the admitted-empty cache warm does not")
    }

    @Test("a missing cache warm fails promptly with observed bridge counts", .timeLimit(.minutes(1)))
    func missingCacheWarmReportsObservedCounts() async {
        let http = MobileFreshHTTP(plain: [], fresh: [])
        let clock = ContinuousClock()
        let started = clock.now

        do {
            try await http.waitForPlainRequests(1, timeout: .milliseconds(20))
            Issue.record("a missing plain cache warm must time out")
        } catch let failure as MobileFreshHTTP.WaitFailure {
            #expect(failure.expected == "plain requests >= 1")
            #expect(failure.observed == MobileFreshHTTP.Counts(
                fresh: 0, plain: 0, early: 0, heldWarm: 0, heldFresh: 0, cancelledWarm: 0
            ))
            #expect(failure.description.contains(
                "fresh=0, plain=0, heldWarm=0, heldFresh=0, cancelledWarm=0"
            ))
            #expect(started.duration(to: clock.now) < .seconds(1),
                    "the fixture deadline must report instead of consuming executor time indefinitely")
        } catch {
            Issue.record("unexpected cache-warm wait error: \(error)")
        }

        #expect(await http.pendingWaiterCount() == 0, "a timed-out wait must release its continuation")
    }

    @Test("cancelling a cache-warm wait releases its continuation promptly", .timeLimit(.minutes(1)))
    func cancelledCacheWarmWaitReleasesContinuation() async {
        let http = MobileFreshHTTP(plain: [], fresh: [])
        let registration = AsyncStream<Void>.makeStream()
        let waiting = Task {
            try await http.waitForPlainRequests(
                1, timeout: .seconds(30), onWait: { registration.continuation.yield(()) }
            )
        }
        defer {
            waiting.cancel()
            registration.continuation.finish()
        }
        var registrations = registration.stream.makeAsyncIterator()
        guard await registrations.next() != nil else {
            Issue.record("the cache-warm waiter did not register")
            return
        }
        let clock = ContinuousClock()
        let started = clock.now

        waiting.cancel()
        do {
            try await waiting.value
            Issue.record("a cancelled cache-warm wait must throw CancellationError")
        } catch is CancellationError {
            // Expected: cancellation owns and releases the registered continuation.
        } catch {
            Issue.record("unexpected cancelled cache-warm wait error: \(error)")
        }

        #expect(started.duration(to: clock.now) < .seconds(1))
        #expect(await http.pendingWaiterCount() == 0, "a cancelled wait must release its continuation")
    }

    @Test("real limited bridge preserves a stale authoritative empty")
    func realBridgeLimitedRetainsStaleEmpty() async throws {
        let http = MobileFreshHTTP(plain: [.empty], fresh: [.empty, .limited])
        let rig = try await localBridgeCoordinator(http: http)

        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context, fresh: true
        )
        #expect(rig.coordinator.choices.isEmpty)
        #expect(rig.coordinator.sourceRefreshNotice == nil)
        try await http.waitForPlainRequests(1)
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context, fresh: true
        )
        #expect(rig.coordinator.phase == .choosing)
        #expect(rig.coordinator.choices.isEmpty)
        #expect(rig.coordinator.sourceRefreshNotice?.contains("limiting") == true)
        let counts = await http.counts()
        #expect(counts.fresh == 2)
        #expect(counts.plain == 1, "only the admitted empty warms; limited never does")
        #expect(counts.early == 2, "both viewer retries ask early; the background warm waits for full coverage")
    }

    @Test("paired approval revision cancels a held old warm and the new scope warms")
    func pairedCapabilityReplacementCancelsWarm() async throws {
        let old = MobilePlaybackSourceAuthority.paired(
            navigation: "household:h:profile:p:kid", policy: "policy-a",
            policyRevision: 7, addonRevision: 11
        )
        let new = MobilePlaybackSourceAuthority.paired(
            navigation: "household:h:profile:p:kid", policy: "policy-a",
            policyRevision: 7, addonRevision: 12
        )
        try await assertHeldWarmReplacement(old: old, replacement: new)
    }

    @Test("approval replacement expires that title's plan without another source request",
          .timeLimit(.minutes(1)))
    func pairedApprovalReplacementExpiresTitlePlan() async throws {
        // The fixture's household publishes no routes table, so this install is an ordinary producer: a fresh ask
        // reaches it as the plain request (no Den extension), and there is no separate cache fill.
        let http = MobileFreshHTTP(plain: [.streams("old choice")], fresh: [])
        let fixture = try await MobileCommandFixture.open(
            kidTitle: true, addonManifest: MobileFreshHTTP.manifest, addonHTTP: http
        )
        defer { fixture.close() }
        let session = try #require(fixture.state.pairedLibrarySession)
        // Isolate the title-membership edit from add-on configuration notifications: neither global authority is
        // allowed to move for this control pass.
        session.onAddonAuthorityChanged = nil
        let authority = fixture.state.playbackSourceAuthority
        let request = MobilePlaybackSourceRequest(
            item: MediaItem(
                identifier: MobileCommandFixture.titleID, title: "Command Movie", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
            ),
            episode: nil, fresh: true, authority: authority
        )
        let resolver = fixture.state.playbackSources
        guard case .sources(let choices, _) = await resolver.resolve(request), let choice = choices.first else {
            Issue.record("the old authority should resolve one production source")
            return
        }
        let beforeReauthorization = await http.counts()
        #expect(beforeReauthorization.fresh == 0)
        #expect(beforeReauthorization.plain == 1)
        let revision = session.metadataAuthorityRevision

        try await fixture.replaceKidTitleApprovals(Set<MediaIdentifier>())
        await session.synchronize()
        #expect(session.metadataAuthorityRevision == revision,
                "one title edit must keep unrelated source/cache authority warm")

        guard case .unavailable = await resolver.prepare(choiceID: choice.id, for: request) else {
            Issue.record("the old resolved capability must not publish a playback plan")
            return
        }
        let afterReauthorization = await http.counts()
        #expect(afterReauthorization.fresh == 0, "metadata replacement must not need another source request")
        #expect(afterReauthorization.plain == 1, "approval reauthorization must not add work")
    }

    @Test("a stale held resolve cannot restore its old scope or cancel the replacement warm")
    func staleResolveCannotRestoreWarmScope() async throws {
        let old = MobilePlaybackSourceAuthority.paired(
            navigation: "household:h:profile:p:kid", policy: "policy-a",
            policyRevision: 7, addonRevision: 11
        )
        let replacement = MobilePlaybackSourceAuthority.paired(
            navigation: "household:h:profile:p:kid", policy: "policy-b",
            policyRevision: 8, addonRevision: 12
        )
        let http = MobileFreshHTTP(
            plain: [.streams("new")], fresh: [.streams("old"), .streams("new")],
            heldWarmCount: 1, heldFreshCount: 1
        )
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let idSource = MobileFreshIDSource()
        bridge.activateCacheWarmScope(old)
        let stale = Task {
            await bridge.resolve(
                MobilePlaybackSourceRequest(
                    item: item(type: .movie), episode: nil, fresh: true, authority: old
                ), idSource: idSource, authorizedManifests: [MobileFreshHTTP.manifest]
            )
        }
        try await http.waitForHeldFresh()

        bridge.activateCacheWarmScope(replacement)
        let current = try #require(await bridge.resolve(
            MobilePlaybackSourceRequest(
                item: item(type: .movie), episode: nil, fresh: true, authority: replacement
            ), idSource: idSource, authorizedManifests: [MobileFreshHTTP.manifest]
        ))
        bridge.ownCacheWarm(current, authority: replacement)
        try await http.waitForHeldWarm()
        await http.releaseHeldFresh()
        let staleBatch = try #require(await stale.value)
        bridge.ownCacheWarm(staleBatch, authority: old)
        for _ in 0..<20 { await Task.yield() }

        let beforeCleanup = await http.counts()
        #expect(beforeCleanup.fresh == 2)
        #expect(beforeCleanup.plain == 1, "the stale A result cannot start a second warm")
        #expect(beforeCleanup.cancelledWarm == 0, "the stale A result cannot cancel B's held warm")
        bridge.cancelCacheWarm()
        try await http.waitForCancelledWarm()
    }

    @Test("continuation identity survives equal labels and reordered bridge answers")
    func continuationIdentityUsesExactBingeGroup() async throws {
        let http = MobileFreshHTTP(
            plain: [
                .groupedReleases([("Same label", "other"), ("Same label", " chosen ")]),
                .groupedReleases([("Same label", "chosen"), ("Same label", "other")]),
            ],
            fresh: []
        )
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let request = MobilePlaybackSourceRequest(item: item(type: .movie), episode: nil)
        let first = try #require(await bridge.resolve(
            request, idSource: MobileFreshIDSource(), authorizedManifests: [MobileFreshHTTP.manifest]
        ))
        #expect(bridge.continuationChoiceID(in: first, bingeGroup: "chosen", preferredResolution: nil)
            == first.choices[1].id)
        #expect(bridge.continuationChoiceID(in: first, bingeGroup: "missing", preferredResolution: nil)
            == first.choices[0].id)

        let reordered = try #require(await bridge.resolve(
            request, idSource: MobileFreshIDSource(), authorizedManifests: [MobileFreshHTTP.manifest]
        ))
        #expect(bridge.continuationChoiceID(in: reordered, bingeGroup: "chosen", preferredResolution: nil)
            == reordered.choices[0].id)
    }

    @Test("next episode keeps the quality being watched when no release shares the family, as Apple TV does")
    func continuationFollowsPlayedResolution() async throws {
        let http = MobileFreshHTTP(
            plain: [.attributedReleases([
                .init(title: "Show.S01E02.2160p.WEB", group: "pack-a", attributes: #""resolution":"2160p""#),
                .init(title: "Show.S01E02.1080p.WEB", group: "pack-b", attributes: #""resolution":"1080p""#),
                .init(title: "Show.S01E02.720p.WEB", group: "pack-c", attributes: #""resolution":"720p""#),
            ])],
            fresh: []
        )
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let batch = try #require(await bridge.resolve(
            MobilePlaybackSourceRequest(item: item(type: .tv), episode: EpisodeCoord(season: 1, episode: 2)),
            idSource: MobileFreshIDSource(), authorizedManifests: [MobileFreshHTTP.manifest]
        ))
        let picked = try #require(batch.choices.first {
            $0.id == bridge.continuationChoiceID(in: batch, bingeGroup: "pack-of-episode-one",
                                                 preferredResolution: .hd720)
        })
        #expect(picked.label == "Show.S01E02.720p.WEB")
        #expect(picked.facts.resolution == .hd720)
        #expect(bridge.continuationChoiceID(in: batch, bingeGroup: "pack-of-episode-one", preferredResolution: nil)
            == batch.choices.first?.id, "nothing to match falls back to the ranker's first, as on Apple TV")
    }

    @Test("next episode never auto-continues into a source needing preparation while a ready one can play")
    func continuationSkipsUncachedFamilyMatch() async throws {
        let http = MobileFreshHTTP(
            plain: [.attributedReleases([
                .init(title: "Show.S01E02.1080p.PACK", group: "pack-a",
                      attributes: #""resolution":"1080p""#,
                      denSource: #""sourceOptionId":"opt-pack","readiness":"unavailable","actions":["prepare"]"#),
                .init(title: "Show.S01E02.1080p.WEB", group: "pack-b",
                      attributes: #""resolution":"1080p""#,
                      denSource: #""sourceOptionId":"opt-web","readiness":"ready","actions":["play"]"#),
            ])],
            fresh: [],
            sourcePresentation: true
        )
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let batch = try #require(await bridge.resolve(
            MobilePlaybackSourceRequest(item: item(type: .tv), episode: EpisodeCoord(season: 1, episode: 2)),
            idSource: MobileFreshIDSource(), authorizedManifests: [MobileFreshHTTP.manifest]
        ))
        let picked = try #require(batch.choices.first {
            $0.id == bridge.continuationChoiceID(in: batch, bingeGroup: "pack-a", preferredResolution: nil)
        })
        #expect(picked.label == "Show.S01E02.1080p.WEB")
    }

    @Test("local add-on removal cancels a held old warm and a reinstalled scope warms")
    func localCapabilityRemovalCancelsWarm() async throws {
        let secure = InMemorySecureStore()
        let store = MobileLocalAddonStore(secure: secure)
        try #require(await store.install(
            MobileFreshHTTP.manifest.absoluteString, inspect: { _ in .ready }, isCurrent: { true }
        ).isInstalled)
        let installed = try #require((await store.displayed { _ in .ready })?.first)
        let old = MobilePlaybackSourceAuthority.local(navigation: "local", addonRevision: 1)
        let removed = MobilePlaybackSourceAuthority.local(navigation: "local", addonRevision: 2)
        let reinstalled = MobilePlaybackSourceAuthority.local(navigation: "local", addonRevision: 3)
        let http = MobileFreshHTTP(plain: [.streams("old"), .streams("new")],
                                   fresh: [.streams("old"), .streams("new")], heldWarmCount: 1)
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let idSource = MobileFreshIDSource()
        bridge.activateCacheWarmScope(old)
        let first = try #require(await store.perform { manifests in
            await bridge.resolve(
                MobilePlaybackSourceRequest(item: item(type: .movie), episode: nil, fresh: true, authority: old),
                idSource: idSource, authorizedManifests: manifests
            )
        }.flatMap { $0 })
        bridge.ownCacheWarm(first, authority: old)
        try await http.waitForHeldWarm()

        try #require(await store.remove(installed.id))
        bridge.activateCacheWarmScope(removed)
        try await http.waitForCancelledWarm()
        try #require(await store.install(
            "https://hearth.example/den/replacement/manifest.json", inspect: { _ in .ready }, isCurrent: { true }
        ).isInstalled)
        bridge.activateCacheWarmScope(reinstalled)
        let second = try #require(await store.perform { manifests in
            await bridge.resolve(
                MobilePlaybackSourceRequest(
                    item: item(type: .movie), episode: nil, fresh: true, authority: reinstalled
                ), idSource: idSource, authorizedManifests: manifests
            )
        }.flatMap { $0 })
        bridge.ownCacheWarm(second, authority: reinstalled)
        try await http.waitForPlainRequests(2)
        let counts = await http.counts()
        #expect(counts.cancelledWarm == 1)
        #expect(counts.fresh == 2)
        #expect(counts.plain == 2)
    }

    @Test("mobile approved-manifest replacement retires the settled airing provider")
    func mobileAiringManifestReplacement() async throws {
        let http = MobileAiringHTTP()
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, metadataHTTP: http, manifestHTTP: http
        )
        let ref = AiringRef(tmdb: TMDBID(259909))

        #expect(await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.a])[TMDBID(259909)]?.service == "A")
        #expect(await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.a])[TMDBID(259909)]?.service == "A")
        #expect(await http.airingCount(host: "mobile-atlas-a.example") == 1, "same approved base is a memory hit")
        #expect(await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.b])[TMDBID(259909)]?.service == "B")
        #expect(await http.airingCount(host: "mobile-atlas-b.example") == 1,
                "replacement is asked despite A's nine-day settled TTL")
    }

    @Test("mobile profile authority replacement retires same-base airing")
    func mobileAiringProfileReplacement() async {
        let http = MobileAiringHTTP()
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, metadataHTTP: http, manifestHTTP: http
        )
        let old = MobilePlaybackSourceAuthority.paired(
            navigation: "household:h:profile:owner", policy: "owner", policyRevision: 2, addonRevision: 4
        )
        let replacement = MobilePlaybackSourceAuthority.paired(
            navigation: "household:h:profile:kid", policy: "kid", policyRevision: 3, addonRevision: 4
        )
        let ref = AiringRef(tmdb: TMDBID(259909))

        bridge.activateCacheWarmScope(old)
        #expect(await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.a])[TMDBID(259909)]?.service == "A")
        bridge.activateCacheWarmScope(replacement)
        #expect(await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.a])[TMDBID(259909)]?.service == "A")
        #expect(await http.airingCount(host: "mobile-atlas-a.example") == 2,
                "a replacement profile cannot inherit the old profile's settled answer")
    }

    @Test("mobile ignores a held answer after approved-manifest replacement")
    func mobileAiringHeldReplacement() async throws {
        let http = MobileAiringHTTP(holdA: true)
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, metadataHTTP: http, manifestHTTP: http
        )
        let ref = AiringRef(tmdb: TMDBID(259909))
        let old = Task { await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.a]) }
        try await http.waitUntilHeld()
        #expect(await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.b])[TMDBID(259909)]?.service == "B")
        await http.releaseHeld()
        #expect(await old.value.isEmpty)
        #expect(await bridge.airing([ref], authorizedManifests: [MobileAiringHTTP.b])[TMDBID(259909)]?.service == "B")
        #expect(await http.airingCount(host: "mobile-atlas-a.example") == 1)
        #expect(await http.airingCount(host: "mobile-atlas-b.example") == 1)
    }

    @Test("local add-on revisions rotate source capability without replacing navigation authority")
    func localSourceAuthorityRevision() async throws {
        let state = MobileAppState(secure: InMemorySecureStore(), addonHTTP: MobileValidManifestHTTP())
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let before = state.playbackSourceAuthority(for: context)

        try #require(await state.installLocalAddon(MobileFreshHTTP.manifest.absoluteString))
        let installed = try #require(await state.localAddonManifests()?.first)
        let afterInstall = state.playbackSourceAuthority(for: context)
        #expect(afterInstall != before)
        #expect(MobileContentContext(state: state, library: library) == context)

        try #require(await state.removeLocalAddon(installed.id))
        #expect(state.playbackSourceAuthority(for: context) != afterInstall)
        #expect(MobileContentContext(state: state, library: library) == context)
    }

    @Test("installing or removing a stream add-on clears the dead-release marks, as on Apple TV")
    func addonChangeClearsDeadMarks() async throws {
        let state = MobileAppState(secure: InMemorySecureStore(), addonHTTP: MobileValidManifestHTTP())
        await state.start()
        state.continueLocally()
        _ = state.availability   // the add-ons in use when the marks below are made
        let dead = URL(string: "https://media.example/dead.mkv")!
        let content = "movie:\(UUID().uuidString):-1:-1"
        DeadStreamStore.standard.markDead(dead, content: content)

        try #require(await state.installLocalAddon(MobileFreshHTTP.manifest.absoluteString))
        #expect(!DeadStreamStore.standard.isDead(dead, content: content), "a mark made under the old add-ons is gone")

        DeadStreamStore.standard.markDead(dead, content: content)
        let installed = try #require(await state.localAddonManifests()?.first)
        try #require(await state.removeLocalAddon(installed.id))
        #expect(!DeadStreamStore.standard.isDead(dead, content: content))
    }

    @Test("ordinary confirmed empty is an authoritative unavailable state, not a transport failure")
    func ordinaryConfirmedEmptyPresentation() async throws {
        let http = MobileFreshHTTP(plain: [.empty], fresh: [])
        let rig = try await localBridgeCoordinator(http: http)
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context, automaticallyChoose: true
        )
        guard case .unavailable(let message) = rig.coordinator.phase else {
            Issue.record("ordinary confirmed empty should use the unavailable presentation")
            return
        }
        #expect(message == "No playable release is available for this title.")
        #expect(rig.coordinator.choices.isEmpty)
        #expect(rig.coordinator.sourceRefreshNotice == nil)
        let counts = await http.counts()
        #expect(counts.fresh == 0)
        #expect(counts.plain == 1)
    }

    @Test("an authority change while preparing a selected capability cannot create a player")
    func staleAuthorityDuringPrepare() async throws {
        let choice = source("release", "1080p")
        let resolver = ControlledPreparationResolver(choice: choice)
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)
        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context
        )

        let preparing = Task { await coordinator.choose(choice) }
        try await resolver.waitUntilPreparing()
        state.showPairing()
        await resolver.releasePlan(for: title)
        await preparing.value

        #expect(coordinator.player == nil)
        guard case .failed(let message) = coordinator.phase else {
            Issue.record("stale preparation must fail closed")
            return
        }
        #expect(message.contains("profile"))
    }

    @Test("movie resume seconds reach the resolved playback plan")
    func movieResume() async throws {
        let resolver = ImmediateResolver(result: .sources([
            source("release", "1080p"),
        ]))
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let title = item(type: .movie)
        await library.updateProgress(title.identifier, to: 0.4, timeSeconds: 321)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context
        )

        #expect(coordinator.phase == .choosing)
        #expect(coordinator.resolvedStartAt == 321)
        await settle(coordinator)
    }

    @Test("changing a release opens cached choices immediately and reports preparation")
    func releaseChangeKeepsPlayer() async throws {
        let choice = source("release", "1080p")
        let resolver = SwitchingResolver(choice: choice)
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        let title = item(type: .movie)

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context
        )
        await coordinator.choose(choice)
        let original = try #require(coordinator.player)
        #expect(original.expectedRuntime == 5_400)

        await coordinator.changeSource()
        #expect(coordinator.player === original)
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.isReleasePickerPresented)
        #expect(await resolver.resolveCallCount() == 1, "Change Release must reuse the active release batch")
        coordinator.cancelChoosing()
        #expect(coordinator.player === original)
        #expect(coordinator.phase == .idle)

        await coordinator.changeSource()
        let switching = Task { await coordinator.choose(choice) }
        try await resolver.waitForReplacementPreparations(1)
        #expect(coordinator.player === original)
        #expect(coordinator.phase == .resolving, "The player shows Switching Release for this phase")
        #expect(!coordinator.isReleasePickerPresented)
        await resolver.releaseReplacementPlan()
        await switching.value
        let replacement = try #require(coordinator.player)
        #expect(replacement !== original)
        #expect(replacement.expectedRuntime == 5_400,
                "release replacement keeps only its authority-bound preparation runtime")
        #expect(coordinator.phase == .idle)

        await coordinator.changeSource()
        let closingDuringSwitch = Task { await coordinator.choose(choice) }
        try await resolver.waitForReplacementPreparations(2)
        coordinator.dismissPlayer()
        await resolver.releaseReplacementPlan()
        await closingDuringSwitch.value
        #expect(coordinator.player == nil)
        #expect(coordinator.choices.isEmpty)
        #expect(coordinator.phase == .idle)
    }

    @Test("Change Release re-resolves a consumed production local batch and preserves playback",
          .timeLimit(.minutes(1)))
    func localReleaseChangeRenewsConsumedBatch() async throws {
        let http = MobileFreshHTTP(
            plain: [
                .releases(["Release A", "Release B"]),
                .releases(["Release A", "Release B"]),
                .releases(["Release A", "Release B"]),
            ],
            fresh: []
        )
        let backendFactory = HandoffBackendFactory(initialProgress: .init(time: 321, duration: 5_400))
        let rig = try await localBridgeCoordinator(http: http, backendFactory: backendFactory.make)

        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context
        )
        let first = try #require(rig.coordinator.choices.first { $0.label == "Release A" })
        await rig.coordinator.choose(first)
        let original = try #require(rig.coordinator.player)
        try await backendFactory.waitForCount(1)
        try await backendFactory.values[0].waitUntilPlaying()
        try await rig.coordinator.waitForPlayerProgressTime(321)

        await rig.coordinator.changeSource()
        #expect(rig.coordinator.player === original)
        #expect(rig.coordinator.choices.map(\.label) == ["Release A", "Release B"])
        #expect((await http.counts()).plain == 2,
                "the consumed local batch must be renewed instead of republishing display choices")
        let second = try #require(rig.coordinator.choices.first { $0.label == "Release B" })
        await rig.coordinator.choose(second)
        let replacement = try #require(rig.coordinator.player)
        #expect(replacement !== original)
        #expect(replacement.source.label == "Release B")
        try await backendFactory.waitForCount(2)
        try await backendFactory.values[1].waitUntilPlaying()
        #expect(backendFactory.values[1].loadedStartAt == 321,
                "release replacement must retain the active player's visible position")

        await rig.coordinator.changeSource()
        #expect((await http.counts()).plain == 3)
        let restored = try #require(rig.coordinator.choices.first { $0.label == "Release A" })
        await rig.coordinator.choose(restored)
        #expect(rig.coordinator.player?.source.label == "Release A",
                "the third production preparation must publish the selected durable visible outcome")
        await settle(rig.coordinator)
    }

    @Test("cancelled production Change Release suppresses its late answer and a retry succeeds",
          .timeLimit(.minutes(1)))
    func localReleaseChangeCancellationAndRetry() async throws {
        let http = MobileFreshHTTP(
            plain: [
                .releases(["Initial"]), .releases(["Cancelled"]), .releases(["Retry"]),
            ], fresh: [], heldPlainRequest: 2
        )
        let rig = try await localBridgeCoordinator(http: http)
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context
        )
        await rig.coordinator.choose(try #require(rig.coordinator.choices.first))
        let original = try #require(rig.coordinator.player)

        let cancelled = Task { await rig.coordinator.changeSource() }
        try await http.waitForHeldPlain()
        rig.coordinator.cancelChoosing()
        await http.releaseHeldPlain()
        await cancelled.value
        #expect(rig.coordinator.player === original)
        #expect(rig.coordinator.phase == .idle)
        #expect(rig.coordinator.choices.isEmpty,
                "a cancelled late production answer cannot reopen the release picker")

        await rig.coordinator.changeSource()
        #expect(rig.coordinator.choices.map(\.label) == ["Retry"])
        await rig.coordinator.choose(try #require(rig.coordinator.choices.first))
        #expect(rig.coordinator.player?.source.label == "Retry")
        #expect((await http.counts()).plain == 3, "retry performs one new production resolution")
        await settle(rig.coordinator)
    }

    @Test("overlapping production Change Release requests retain only the newest resolver batch",
          .timeLimit(.minutes(1)))
    func localReleaseChangeOverlapKeepsNewestBatch() async throws {
        let http = MobileFreshHTTP(
            plain: [
                .releases(["Initial"]), .releases(["Stale"]), .releases(["Current"]),
            ], fresh: [], heldPlainRequest: 2
        )
        let rig = try await localBridgeCoordinator(http: http)
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context
        )
        await rig.coordinator.choose(try #require(rig.coordinator.choices.first))

        let stale = Task { await rig.coordinator.changeSource() }
        try await http.waitForHeldPlain()
        await rig.coordinator.changeSource()
        #expect(rig.coordinator.choices.map(\.label) == ["Current"])
        await http.releaseHeldPlain()
        await stale.value
        #expect(rig.coordinator.choices.map(\.label) == ["Current"],
                "the late resolver result cannot replace the newest displayed batch")
        await rig.coordinator.choose(try #require(rig.coordinator.choices.first))
        #expect(rig.coordinator.player?.source.label == "Current",
                "preparation must use the same newest batch that supplied the visible choice")
        await settle(rig.coordinator)
    }

    @Test("profile replacement rejects a held production Change Release answer",
          .timeLimit(.minutes(1)))
    func localReleaseChangeRejectsProfileReplacement() async throws {
        let http = MobileFreshHTTP(
            plain: [.releases(["Initial"]), .releases(["Stale"])],
            fresh: [], heldPlainRequest: 2
        )
        let rig = try await localBridgeCoordinator(http: http)
        await rig.coordinator.begin(
            item: rig.title, episode: nil, runtimeMinutes: 90, state: rig.state,
            library: rig.library, context: rig.context
        )
        await rig.coordinator.choose(try #require(rig.coordinator.choices.first))
        let original = try #require(rig.coordinator.player)

        let changing = Task { await rig.coordinator.changeSource() }
        try await http.waitForHeldPlain()
        rig.state.showPairing()
        await http.releaseHeldPlain()
        await changing.value

        #expect(rig.coordinator.player === original, "authority loss must not replace the retained player")
        #expect(rig.coordinator.choices.isEmpty)
        guard case .failed(let message) = rig.coordinator.phase else {
            Issue.record("profile replacement must publish an explanatory failure")
            return
        }
        #expect(message.contains("profile"))
        await settle(rig.coordinator)
    }

    @Test("the active-player picker Retry performs one fenced fresh request and retains playback",
          .timeLimit(.minutes(1)))
    // This one regression deliberately follows the concrete picker through refused, admitted and reopened states.
    // swiftlint:disable:next function_body_length
    func activePlayerPickerRetryRefreshesInPlace() async throws {
        let old = source("old", "Old 1080p")
        let replacement = source("replacement", "Replacement 4K")
        let oldCaveat = StreamListCaveat(
            staleSince: Date(timeIntervalSince1970: 1_000), unansweredSources: 1, lateSources: 0
        )
        let replacementCaveat = StreamListCaveat(
            staleSince: nil, unansweredSources: 0, lateSources: 1
        )
        let resolver = ActiveRefreshResolver(choice: old, caveat: oldCaveat)
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()

        await coordinator.begin(
            item: item(type: .movie), episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context
        )
        await coordinator.choose(old)
        let original = try #require(coordinator.player)
        await coordinator.changeSource()
        #expect(coordinator.sourceNotice == .coverage(oldCaveat))

        let view = MobileNativePlayerView(
            session: original, releaseSources: coordinator.choices,
            isChoosingRelease: coordinator.isReleasePickerPresented,
            isLoadingReleases: coordinator.phase == .resolving,
            sourceNotice: coordinator.sourceNotice, handoffFailure: coordinator.handoffFailure,
            onClose: {}, onChangeSource: {},
            onRetrySource: { Task { await coordinator.retryActiveSourceRefresh() } },
            onSelectRelease: { _ in }, onCancelRelease: {}
        )
        #expect(view.releasePicker.onRetry != nil, "the rendered active-player picker must expose Retry")
        view.releasePicker.onRetry?()
        try await resolver.waitForFreshRequests(1)

        #expect(coordinator.player === original)
        #expect(coordinator.choices == [old], "the prior list stays visible while Retry is resolving")
        #expect(coordinator.sourceNotice == .coverage(oldCaveat))
        #expect(coordinator.isReleasePickerPresented)
        #expect(coordinator.phase == .resolving)
        var requests = await resolver.requests()
        #expect(requests.count == 2, "one visible Retry must issue exactly one additional resolution")
        #expect(requests.last?.fresh == true)
        #expect(requests.last?.earlyAnswer == true)
        #expect(requests.last?.authority == state.playbackSourceAuthority(for: context))

        await resolver.releaseFresh(.limited("Back off and retry."))
        try await waitForSourceRefresh(coordinator)
        #expect(coordinator.player === original)
        #expect(coordinator.choices == [old], "a refused refresh cannot replace the admitted list")
        #expect(coordinator.sourceNotice == .limited("Back off and retry."))

        coordinator.cancelChoosing()
        await coordinator.changeSource()
        #expect(coordinator.choices == [old])
        #expect((await resolver.requests()).count == 2,
                "a refused refresh must leave the prior active batch reusable")

        let admitted = Task { await coordinator.retryActiveSourceRefresh() }
        try await resolver.waitForFreshRequests(2)
        await resolver.releaseFresh(.sources([replacement], caveat: replacementCaveat))
        await admitted.value

        #expect(coordinator.player === original)
        #expect(coordinator.choices == [replacement])
        #expect(coordinator.sourceNotice == .coverage(replacementCaveat))
        #expect(coordinator.isReleasePickerPresented)
        requests = await resolver.requests()
        #expect(requests.count == 3)
        #expect(requests.dropFirst().allSatisfy { $0.fresh && $0.earlyAnswer })
        #expect(requests.allSatisfy { $0.authority == state.playbackSourceAuthority(for: context) })

        coordinator.cancelChoosing()
        #expect(coordinator.player === original)
        await coordinator.changeSource()
        #expect(coordinator.choices == [replacement])
        #expect((await resolver.requests()).count == 3,
                "reopening the refreshed picker must reuse its admitted active list")
        await coordinator.choose(replacement)
        let replacementPlayer = try #require(coordinator.player)
        #expect(replacementPlayer !== original)
        #expect(replacementPlayer.source == replacement)
        let prepared = await resolver.preparedRequests()
        #expect(prepared.count == 2)
        #expect(prepared.last?.fresh == true,
                "the reopened refreshed choice must prepare against the admitted fresh batch")
        #expect(prepared.last?.earlyAnswer == true)
        await settle(coordinator)
    }

    @Test("an active-player Retry suppresses a held answer after source authority replacement",
          .timeLimit(.minutes(1)))
    func activePlayerRetryRejectsStaleSourceAuthority() async throws {
        let old = source("old", "Old 1080p")
        let stale = source("stale", "Stale 4K")
        let caveat = StreamListCaveat(
            staleSince: Date(timeIntervalSince1970: 1_000), unansweredSources: 1, lateSources: 0
        )
        let resolver = ActiveRefreshResolver(choice: old, caveat: caveat)
        let state = MobileAppState(
            secure: InMemorySecureStore(), addonHTTP: MobileValidManifestHTTP(), playbackSources: resolver
        )
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()

        await coordinator.begin(
            item: item(type: .movie), episode: nil, runtimeMinutes: 90, state: state,
            library: library, context: context
        )
        await coordinator.choose(old)
        let original = try #require(coordinator.player)
        await coordinator.changeSource()
        let refresh = Task { await coordinator.retryActiveSourceRefresh() }
        try await resolver.waitForFreshRequests(1)
        let requestedAuthority = try #require(await resolver.requests().last?.authority)
        #expect(requestedAuthority == state.playbackSourceAuthority(for: context))

        try #require(await state.installLocalAddon("https://replacement.example/manifest.json"))
        #expect(state.playbackSourceAuthority(for: context) != requestedAuthority)
        await resolver.releaseFresh(.sources([stale]))
        await refresh.value

        #expect(coordinator.player === original)
        #expect(coordinator.choices == [old])
        #expect(coordinator.sourceNotice == .coverage(caveat))
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.isReleasePickerPresented)
        let requests = await resolver.requests()
        #expect(requests.count == 2, "authority replacement must not start a substitute request")
        #expect(requests.last?.fresh == true)
        #expect(requests.last?.earlyAnswer == true)

        coordinator.cancelChoosing()
        await coordinator.changeSource()
        #expect(coordinator.choices == [old])
        #expect((await resolver.requests()).count == 2)
        await coordinator.choose(old)
        #expect(coordinator.player !== original)
        let prepared = await resolver.preparedRequests()
        #expect(prepared.count == 2)
        #expect(prepared.last?.fresh == false,
                "a stale refresh must leave the prior active preparation context unchanged")
        await settle(coordinator)
    }

    @Test("fixture cleanup preserves SQLite files while a task retains the store", .timeLimit(.minutes(1)))
    func episodeFixtureCleanupRejectsRetainedTask() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-mobile-retained-task-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = root.appendingPathComponent("episodes.sqlite")
        let retainedStore = WeakEpisodeLibraryReference()
        let gate = EpisodeFixtureTaskGate()
        var task: Task<Void, Never>? = try taskRetainingEpisodeStore(
            at: root, observedBy: retainedStore, gate: gate
        )
        try await gate.waitUntilEntered()

        await #expect(throws: EpisodeFixtureRetirementError.self) {
            try await removeEpisodeFixtureRoot(root, afterReleasing: retainedStore, timeout: .zero)
        }
        #expect(FileManager.default.fileExists(atPath: database.path),
                "cleanup must preserve SQLite and its journals while retained work still owns the handle")

        await gate.release()
        await task?.value
        task = nil
        try await removeEpisodeFixtureRoot(root, afterReleasing: retainedStore)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("cancelled fixture cleanup yields while an owner survives, then removes after release",
          .timeLimit(.minutes(1)))
    // swiftlint:disable:next function_body_length
    func forcedCancellationWaitsForFixtureRetirementWithoutSpinning() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-mobile-cancelled-retirement-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = root.appendingPathComponent("episodes.sqlite")
        let retainedStore = WeakEpisodeLibraryReference()
        let ownerGate = EpisodeFixtureTaskGate()
        var owner: Task<Void, Never>? = try taskRetainingEpisodeStore(
            at: root, observedBy: retainedStore, gate: ownerGate
        )
        try await ownerGate.waitUntilEntered()

        let cleanupGate = EpisodeFixtureTaskGate()
        let registration = AsyncStream<Void>.makeStream()
        var cleanupFinished = false
        let cleanup: Task<Result<Void, Error>, Never> = Task { @MainActor in
            await cleanupGate.hold()
            registration.continuation.yield(())
            defer {
                cleanupFinished = true
                registration.continuation.finish()
            }
            do {
                try await removeEpisodeFixtureRoot(
                    root, afterReleasing: retainedStore, timeout: .milliseconds(100)
                )
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        try await cleanupGate.waitUntilEntered()
        cleanup.cancel()
        let clock = ContinuousClock()
        let started = clock.now
        await cleanupGate.release()

        var registrations = registration.stream.makeAsyncIterator()
        #expect(await registrations.next() != nil)
        #expect(!cleanupFinished,
                "cancelled cleanup must suspend between ownership checks instead of busy-spinning to its deadline")

        switch await cleanup.value {
        case .success:
            Issue.record("cleanup must reject a fixture whose EpisodeLibraryModel owner survived cancellation")
        case let .failure(error):
            #expect(error is EpisodeFixtureRetirementError)
        }
        let elapsed = started.duration(to: clock.now)
        #expect(elapsed >= .milliseconds(50), "cancellation must not bypass the bounded ownership wait")
        #expect(elapsed < .seconds(1), "cancelled fixture retirement must remain bounded")
        #expect(retainedStore.value != nil, "the fixture owner must survive the cancelled cleanup attempt")
        #expect(FileManager.default.fileExists(atPath: database.path),
                "cancelled cleanup must preserve SQLite and its journals while the store remains owned")

        await ownerGate.release()
        await owner?.value
        owner = nil
        try await removeEpisodeFixtureRoot(root, afterReleasing: retainedStore)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("natural EOF owns final save and starts exactly one durable next episode", .timeLimit(.minutes(1)))
    func naturalEpisodeHandoff() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let backends = HandoffBackendFactory(initialProgress: .init(time: 0, duration: 0))
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.waitForCount(1)
        let first = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally(publishesProgress: false)

        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)
        let second = try #require(coordinator.player)
        #expect(second !== first)
        #expect(second.episode == EpisodeCoord(season: 1, episode: 2))
        #expect(coordinator.phase == .idle)
        #expect(await resolver.resolveEpisodes() == [1, 2])
        let saved = await fixture.episodes.selections(for: fixture.series.identifier)
            .first { $0.coord == EpisodeCoord(season: 1, episode: 1) }
        #expect(saved?.progress == 1, "the outgoing final receipt must be durable before next playback starts")
        await settle(coordinator)
        }
    }

    @Test("natural EOF advances after the playing episode, not to the profile's first unwatched episode",
          .timeLimit(.minutes(1)))
    func naturalHandoffIgnoresEarlierUnwatchedEpisode() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 3, resolver: resolver) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        // S1E1 stays unfinished, so the series' first unwatched episode is still S1E1 after S1E2 ends; the next
        // episode to play is S1E3.
        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 2), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)

        #expect(await fixture.episodes.seriesState(for: fixture.series.identifier)?.nextUp
                == EpisodeCoord(season: 1, episode: 1))
        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 3))
        #expect(await resolver.resolveEpisodes() == [2, 3])
        #expect(coordinator.handoffFailure == nil)
        await settle(coordinator)
        }
    }

    @Test("natural handoff retry keeps the sequential episode when an earlier episode is unwatched",
          .timeLimit(.minutes(1)))
    func naturalHandoffRetryIgnoresEarlierUnwatchedEpisode() async throws {
        let resolver = HandoffResolver(
            choice: source("release", "1080p"), oneShotEpisode: 3,
            oneShotResolution: .failed("The next episode could not be reached.")
        )
        try await withEpisodeFixture(episodeCount: 3, resolver: resolver) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 2), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        _ = try await waitForHandoffFailure(coordinator)
        first.retryHandoff()
        try await resolver.waitForResolveCount(3)
        try await backends.waitForCount(2)

        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 3))
        #expect(await resolver.resolveEpisodes() == [2, 3, 3])
        #expect(await resolver.prepareEpisodes() == [2, 3])
        #expect(coordinator.handoffFailure == nil)
        await settle(coordinator)
        }
    }

    @Test("next skip warm starts at 180 seconds and repeated progress ticks coalesce", .timeLimit(.minutes(1)))
    func nextEpisodeSkipWarmBoundaryAndCoalescing() async throws {
        let resolver = HandoffResolver(choice: source("release", "Release"), bingeGroup: "season-pack")
        let skip = NextEpisodeSkipWarmRecorder()
        var reports: [PerformanceAudit.Stage] = []
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
            let backends = HandoffBackendFactory(initialProgress: .init(time: 2_219, duration: 2_400))
            let coordinator = MobileNativePlaybackCoordinator(
                backendFactory: backends.make,
                nextEpisodeSkipWarm: { await skip.warm($0, $1, $2, $3) },
                performanceReporter: { stage, _ in reports.append(stage) }
            )
            await coordinator.begin(
                item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
                state: fixture.state, library: fixture.library, context: fixture.context
            )
            await coordinator.choose(resolver.choice)
            try await backends.values[0].waitUntilPlaying()
            for _ in 0..<20 { await Task.yield() }
            #expect(await skip.values().isEmpty)

            backends.values[0].advance(to: 2_220, duration: 2_400)
            backends.values[0].advance(to: 2_250, duration: 2_400)
            backends.values[0].advance(to: 2_300, duration: 2_400)
            try await skip.waitForCount(1)
            while reports.count < 1 { await Task.yield() }
            #expect(await skip.values() == [EpisodeCoord(season: 1, episode: 2)])
            #expect(reports == [.nextEpisodeSkip],
                    "repeated progress ticks must publish only one event for each admitted operation")
            await settle(coordinator)
        }
    }

    @Test("background, authority replacement and dismissal fence a held SkipDB result",
          .timeLimit(.minutes(1)))
    func nextEpisodeSkipReadinessPublicationFence() async throws {
        for action in 0..<3 {
            let resolver = HandoffResolver(
                choice: source("release-\(action)", "Release"), bingeGroup: "season-pack"
            )
            let skip = HeldNextEpisodeSkipWarm()
            var reports: [PerformanceAudit.Stage] = []
            try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
                let backends = HandoffBackendFactory(initialProgress: .init(time: 2_221, duration: 2_400))
                let coordinator = MobileNativePlaybackCoordinator(
                    backendFactory: backends.make,
                    nextEpisodeSkipWarm: { await skip.warm($0, $1, $2, $3) },
                    performanceReporter: { stage, _ in reports.append(stage) }
                )
                await coordinator.begin(
                    item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
                    state: fixture.state, library: fixture.library, context: fixture.context
                )
                await coordinator.choose(resolver.choice)
                try await skip.waitUntilHeld()
                #expect(reports.isEmpty)

                switch action {
                case 0:
                    coordinator.setSpeculativePlaybackWorkActive(false)
                case 1:
                    let old = fixture.state.playbackSourceAuthority(for: fixture.context)
                    try #require(await fixture.state.installLocalAddon(
                        "https://skip-authority-replacement.example/manifest.json"
                    ))
                    #expect(fixture.state.playbackSourceAuthority(for: fixture.context) != old)
                default:
                    coordinator.dismissPlayer()
                }
                await skip.releaseHeld()
                try await Task.sleep(for: .milliseconds(20))
                #expect(reports.isEmpty,
                        "a stale SkipDB answer must not publish next-episode readiness")
                await settle(coordinator)
            }
        }
    }

    @Test("next runtime context prefers exact metadata and never reuses the outgoing runtime")
    func nextEpisodeRuntimeContext() {
        let episodes = [
            Episode(id: TMDBID(1), episodeNumber: 1, seasonNumber: 1, name: "One", overview: "",
                    stillPath: nil, airDate: nil, runtime: 44, voteAverage: 0),
            Episode(id: TMDBID(2), episodeNumber: 2, seasonNumber: 1, name: "Two", overview: "",
                    stillPath: nil, airDate: nil, runtime: 51, voteAverage: 0),
            Episode(id: TMDBID(22), episodeNumber: 2, seasonNumber: 1, name: "Two corrected", overview: "",
                    stillPath: nil, airDate: nil, runtime: 52, voteAverage: 0),
        ]
        let context = MobileEpisodeRuntimeContext(episodes: episodes, seriesFallback: 47)
        #expect(context.runtimeMinutes(for: EpisodeCoord(season: 1, episode: 2)) == 52)
        #expect(context.runtimeMinutes(for: EpisodeCoord(season: 1, episode: 3)) == 47)
        #expect(context.runtimeMinutes(for: EpisodeCoord(season: 1, episode: 2)) != 44)
    }

    @Test("missing series shape uses the authority-bound sequential episode instead of declaring a finale",
          .timeLimit(.minutes(1)))
    func missingShapeDoesNotBecomeFalseFinale() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver, includesShape: false) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        #expect(first.nextEpisode == EpisodeCoord(season: 1, episode: 2))
        #expect(await fixture.episodes.seriesState(for: fixture.series.identifier) == nil)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)

        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        #expect(coordinator.handoffFailure == nil)
        await settle(coordinator)
        }
    }

    @Test("missing next metadata retry re-reads authoritative shape and advances",
          .timeLimit(.minutes(1)))
    func missingNextMetadataRecoversAfterShapeArrives() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, includesShape: false, includesSequentialRow: false
        ) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        #expect(first.nextEpisode == nil)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        _ = try await waitForHandoffFailure(coordinator)

        #expect(coordinator.player === first)
        #expect(first.phase == .retired)
        #expect(first.handoffRetryAvailable,
                "natural retry must remain executable even before a next coordinate is known")
        #expect(await resolver.resolveEpisodes() == [1])

        try await fixture.episodes.note(episodeDetail(fixture.series, episodeCount: 2))
        first.retryHandoff()
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)

        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        #expect(coordinator.handoffFailure == nil)
        await settle(coordinator)
        }
    }

    @Test("Next before playback evidence needs no write receipt and still advances", .timeLimit(.minutes(1)))
    func earlyNextHasSuccessfulNoWriteReceipt() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate()
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        coordinator.player?.requestNextEpisode()
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)

        #expect(gate.count() == 0, "no playback evidence means there is no mutation to persist")
        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        await settle(coordinator)
        }
    }

    @Test("an exact already-durable final position is an accepted no-op", .timeLimit(.minutes(1)))
    func exactDurableReceiptAvoidsWrite() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate()
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await coordinator.waitForPlayerProgressTime(1_440)
        try await waitForEpisodeOnePlaying(fixture)
        _ = try await fixture.episodes.record(
            series: fixture.series, season: 1, episode: 1,
            progress: 0.6, seconds: 1_440, playing: false
        )
        coordinator.player?.requestNextEpisode()
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)

        #expect(gate.count() == 0, "the in-memory durable read avoids an idempotent SQLite write")
        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        await settle(coordinator)
        }
    }

    @Test("expected runtime saves zero-duration progress once and a later source duration wins",
          .timeLimit(.minutes(1)))
    func expectedRuntimeFallbackAndSourceUpgrade() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        let title = item(type: .movie)
        let state = MobileAppState(
            secure: InMemorySecureStore(), playbackSources: resolver,
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let cadence = MobileFinalReceiptGate()
        let backends = HandoffBackendFactory(initialProgress: .init(time: 0, duration: 0))
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistProgressReceipt: cadence.persist
        )

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 40,
            state: state, library: library, context: context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        #expect(player.expectedRuntime == 2_400)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 600, duration: 0)
        try await cadence.waitForCompletions(1)
        let fallbackSaved = try #require(await library.durableRecord(title.identifier))
        #expect(fallbackSaved.progress.value == 0.25 && fallbackSaved.timeSeconds == 600)

        backends.values[0].advance(to: 900, duration: .nan)
        backends.values[0].advance(to: 900, duration: 3_600)
        try await waitForPlaybackState(
            "the source duration 3600 s", observed: { player.waitDescription },
            until: { player.progress.duration == 3_600 }
        )
        #expect(cadence.count() == 1, "duration fallback adds no poll or save-cadence work")
        #expect(await player.finish())
        let sourceSaved = try #require(await library.durableRecord(title.identifier))
        #expect(sourceSaved.progress.value == 0.25, "a later authoritative source duration wins over metadata")
        #expect(sourceSaved.timeSeconds == 900 && sourceSaved.playing == false)
        coordinator.invalidate()
    }

    @Test("exact episode runtime saves nonfinite-duration dismissal progress", .timeLimit(.minutes(1)))
    func exactEpisodeRuntimeDismissal() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
            let backends = HandoffBackendFactory(initialProgress: .init(time: 0, duration: 0))
            let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

            await coordinator.begin(
                item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
                state: fixture.state, library: fixture.library, context: fixture.context
            )
            await coordinator.choose(resolver.choice)
            let player = try #require(coordinator.player)
            #expect(player.expectedRuntime == 2_400)
            try await backends.values[0].waitUntilPlaying()
            backends.values[0].advance(to: 1_440, duration: .infinity)
            try await waitForPlaybackState(
                "persisted progress 0.6", observed: { player.waitDescription },
                until: { player.persistedViewing.progress == 0.6 }
            )

            coordinator.dismissPlayer()
            try await backends.values[0].waitUntilIdle()
            let saved = try #require(await fixture.episodes.playbackReceipt(
                for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
            ))
            #expect(saved.progress == 0.6 && saved.seconds == 1_440 && saved.playing == false)
        }
    }

    @Test("absent and invalid expected runtimes do not invent progress", .timeLimit(.minutes(1)))
    func absentAndInvalidExpectedRuntime() async throws {
        for runtimeMinutes: Int? in [nil, 0, -1] {
            let resolver = HandoffResolver(choice: source("release", "1080p"))
            let title = item(type: .movie)
            let state = MobileAppState(
                secure: InMemorySecureStore(), playbackSources: resolver,
                testingLibrarySeed: [LibraryRecord(
                    id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
                )]
            )
            let library = try #require(state.library)
            let backends = HandoffBackendFactory(initialProgress: .init(time: 0, duration: 0))
            let cadence = MobileFinalReceiptGate()
            let coordinator = MobileNativePlaybackCoordinator(
                backendFactory: backends.make, persistProgressReceipt: cadence.persist
            )

            await coordinator.begin(
                item: title, episode: nil, runtimeMinutes: runtimeMinutes,
                state: state, library: library, context: MobileContentContext(state: state, library: library)
            )
            await coordinator.choose(resolver.choice)
            let player = try #require(coordinator.player)
            #expect(player.expectedRuntime == nil)
            try await backends.values[0].waitUntilPlaying()
            backends.values[0].advance(to: 600, duration: .nan)
            try await player.waitForProgressTime(600)
            #expect(await player.finish(), "no eligible receipt is a successful no-op")
            #expect(cadence.count() == 0)
            let unchanged = try #require(await library.durableRecord(title.identifier))
            #expect(unchanged.progress.value == 0 && unchanged.timeSeconds == nil)
            coordinator.invalidate()
        }
        #expect(MobileNativePlaybackCoordinator.expectedRuntime(minutes: nil) == nil)
        #expect(MobileNativePlaybackCoordinator.expectedRuntime(minutes: 0) == nil)
        #expect(MobileNativePlaybackCoordinator.expectedRuntime(minutes: -1) == nil)
    }

    @Test("exact episode metadata wins over the title runtime")
    func exactEpisodeRuntimeSelection() {
        let coord = EpisodeCoord(season: 2, episode: 3)
        let exact = Episode(
            id: TMDBID(23), episodeNumber: 3, seasonNumber: 2, name: "Exact", overview: "",
            stillPath: nil, airDate: nil, runtime: 37, voteAverage: 0
        )
        #expect(MobileEpisodeSourceActionPolicy.runtimeMinutes(for: coord, in: [exact], fallback: 45) == 37)
        #expect(MobileEpisodeSourceActionPolicy.runtimeMinutes(for: coord, in: [], fallback: 45) == 45)
        #expect(MobileEpisodeSourceActionPolicy.runtimeMinutes(for: coord, in: [], fallback: 0) == nil)
    }

    @Test("a completed movie cannot cover a new partial replay receipt", .timeLimit(.minutes(1)))
    func movieReplayUsesNewViewing() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        let title = item(type: .movie)
        var completed = LibraryRecord(
            id: title.identifier, status: .watched, progress: 1, timeSeconds: 2_400, playing: false,
            addedAt: Date(), title: title.title, at: Date()
        )
        completed.viewing = 4
        let state = MobileAppState(
            secure: InMemorySecureStore(), playbackSources: resolver, testingLibrarySeed: [completed]
        )
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 40, state: state,
            library: library, context: context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForProgressTime(1_440)
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 1, seconds: 2_400, playing: false, viewing: 4,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 5
        ))
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 1, seconds: 2_400, playing: false, viewing: 6,
            desiredProgress: 1, desiredSeconds: 2_400, desiredViewing: 5
        ), "a newer viewing is a distinct playback claim, even when its progress covers the stale receipt")

        #expect(await player.finish())
        let saved = try #require(await library.durableRecord(title.identifier))
        #expect(saved.viewing == 5)
        #expect(saved.progress.value == 0.6)
        #expect(saved.timeSeconds == 1_440)
        #expect(saved.playing == false)
        coordinator.invalidate()
    }

    @Test("an inactive movie keeps its raw viewing identity through native playback", .timeLimit(.minutes(1)))
    func inactiveMoviePlaybackUsesRawViewing() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        let title = item(type: .movie)
        var inactive = LibraryRecord(
            id: title.identifier, status: .watched, progress: 1, timeSeconds: 2_400, playing: false,
            addedAt: Date(), title: title.title, at: Date()
        )
        inactive.viewing = 4
        inactive.isDeleted = Stamped(true, at: Date().addingTimeInterval(1))
        let state = MobileAppState(
            secure: InMemorySecureStore(), playbackSources: resolver, testingLibrarySeed: [inactive]
        )
        let library = try #require(state.library)
        #expect(library.record(title.identifier) == nil, "inactive records stay out of active presentation")
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 40, state: state, library: library,
            context: MobileContentContext(state: state, library: library)
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        #expect(player.persistedViewing == .init(progress: 1, viewing: 4))
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForPersistedViewing(.init(progress: 0.6, viewing: 5))

        #expect(await player.finish())
        let saved = try #require(await library.durableRecord(title.identifier))
        #expect(saved.viewing == 5 && saved.progress.value == 0.6 && saved.playing == false)
        #expect(!saved.isDeleted.value, "positive explicit playback must reactivate the durable title")
        #expect(library.record(title.identifier)?.id == title.identifier)
        #expect(library.continueWatching.map(\.id).contains(title.identifier))
        coordinator.invalidate()
    }

    @Test("a completed episode cannot cover a new partial replay receipt", .timeLimit(.minutes(1)))
    func episodeReplayUsesNewViewing() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, initialProgress: 1,
            initialSeconds: 2_400, initialPlaying: false
        ) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForProgressTime(1_440)
        #expect(!PlaybackReceiptCoverage.covers(
            progress: 1, seconds: 2_400, playing: false, viewing: 0,
            desiredProgress: 0.6, desiredSeconds: 1_440, desiredViewing: 1
        ))

        #expect(await player.finish())
        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(saved.viewing == 1)
        #expect(saved.progress == 0.6)
        #expect(saved.seconds == 1_440)
        #expect(saved.playing == false)
        coordinator.invalidate()
        }
    }

    @Test("EOF waits for a held cadence receipt before classifying its replay viewing", .timeLimit(.minutes(1)))
    func heldCadenceReceiptPrecedesFinalReplayReceipt() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, initialProgress: 1,
            initialSeconds: 2_400, initialPlaying: false
        ) { fixture in
        let backends = HandoffBackendFactory()
        let cadenceGate = MobileFinalReceiptGate(holdsFirst: true)
        let finalGate = MobileFinalReceiptGate()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: finalGate.persist,
            persistProgressReceipt: cadenceGate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await cadenceGate.waitForArrivals(1)

        backends.values[0].finishNaturally()
        try await player.waitUntilRetiredAfterCompletion()
        #expect(finalGate.count() == 0, "final receipt waits for the session-owned replay identity")
        cadenceGate.release()
        try await finalGate.waitForCompletions(1)
        try await resolver.waitForResolveCount(2)

        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(saved.viewing == 1 && saved.progress == 1 && saved.playing == false)
        #expect(player.phase != .superseded)
        await settle(coordinator)
        }
    }

    @Test("a movie replay completion cannot reuse its prior completed viewing", .timeLimit(.minutes(1)))
    func movieReplayCompletionKeepsEnteredViewing() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        let title = item(type: .movie)
        var completed = LibraryRecord(
            id: title.identifier, status: .watched, progress: 1, timeSeconds: 2_400, playing: false,
            addedAt: Date(), title: title.title, at: Date()
        )
        completed.viewing = 4
        let state = MobileAppState(
            secure: InMemorySecureStore(), playbackSources: resolver, testingLibrarySeed: [completed]
        )
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let backends = HandoffBackendFactory()
        let gate = MobileFinalReceiptGate()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 40, state: state,
            library: library, context: context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForProgressTime(1_440)
        try await waitForPlaybackState(
            "the library record to enter viewing 5",
            observed: { "viewing=\(String(describing: library.record(title.identifier)?.viewing))" },
            until: { library.record(title.identifier)?.viewing == 5 }
        )
        try await player.waitForPersistedViewing(.init(progress: 0.6, viewing: 5))

        player.togglePlayback()
        _ = await library.updateProgress(
            title.identifier, to: 0.6, timeSeconds: 1_440, playing: false, syncsSoon: true
        )
        let paused = try #require(await library.durableRecord(title.identifier))
        #expect(paused.viewing == 5 && paused.progress.value == 0.6 && paused.playing == false)
        player.togglePlayback()
        backends.values[0].finishNaturally()
        try await gate.waitForCompletions(1)

        let saved = try #require(await library.durableRecord(title.identifier))
        #expect(saved.viewing == 5, "completion belongs to the replay viewing entered by the partial save")
        #expect(saved.progress.value == 1)
        #expect(saved.playing == false)
        coordinator.invalidate()
    }

    @Test("an episode replay completion cannot reuse its prior completed viewing", .timeLimit(.minutes(1)))
    func episodeReplayCompletionKeepsEnteredViewing() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, initialProgress: 1,
            initialSeconds: 2_400, initialPlaying: false, initialViewing: 4
        ) { fixture in
        let backends = HandoffBackendFactory()
        let gate = MobileFinalReceiptGate()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForProgressTime(1_440)
        try await waitForEpisodeOneReceiptViewing(fixture, 5)
        try await player.waitForPersistedViewing(.init(progress: 0.6, viewing: 5))

        player.togglePlayback()
        _ = try await fixture.episodes.record(
            series: fixture.series, season: 1, episode: 1,
            progress: 0.6, seconds: 1_440, playing: false
        )
        let paused = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(paused.viewing == 5 && paused.progress == 0.6 && paused.playing == false)
        player.togglePlayback()
        backends.values[0].finishNaturally()
        try await gate.waitForCompletions(1)
        try await resolver.waitForResolveCount(2)

        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(saved.viewing == 5, "completion belongs to the replay viewing entered by the partial save")
        #expect(saved.progress == 1)
        #expect(saved.playing == false)
        await settle(coordinator)
        }
    }

    @Test("a newer movie viewing supersedes a stale natural receipt without a write", .timeLimit(.minutes(1)))
    func newerMovieViewingStopsStaleCompletion() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        let title = item(type: .movie)
        var completed = LibraryRecord(
            id: title.identifier, status: .watched, progress: 1, timeSeconds: 2_400, playing: false,
            addedAt: Date(), title: title.title, at: Date()
        )
        completed.viewing = 4
        let state = MobileAppState(
            secure: InMemorySecureStore(), playbackSources: resolver, testingLibrarySeed: [completed]
        )
        let library = try #require(state.library)
        let backends = HandoffBackendFactory()
        let gate = MobileFinalReceiptGate(holdsFirst: true)
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 40, state: state, library: library,
            context: MobileContentContext(state: state, library: library)
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForPersistedViewing(.init(progress: 0.6, viewing: 5))

        backends.values[0].finishNaturally()
        try await gate.waitForArrivals(1)
        #expect(await library.updateProgress(
            title.identifier, to: 1, timeSeconds: 2_400, playing: false, expectedViewing: 5
        ))
        #expect(await library.updateProgress(
            title.identifier, to: 0.1, timeSeconds: 240, playing: false, expectedViewing: 5
        ))
        gate.release()
        try await player.waitForPhase(.superseded)

        let newer = try #require(await library.durableRecord(title.identifier))
        #expect(newer.viewing == 6 && newer.progress.value == 0.1 && newer.playing == false)
        #expect(gate.count() == 1, "the newer viewing arrived after the final preflight")
        #expect(player.finalReceiptFailure == nil)
        #expect(!player.finalReceiptRetryAvailable)
        #expect(!player.transportControlsAvailable)
        coordinator.invalidate()
    }

    @Test("a newer episode viewing supersedes stale EOF without requesting Next", .timeLimit(.minutes(1)))
    func newerEpisodeViewingStopsStaleHandoff() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, initialProgress: 1,
            initialSeconds: 2_400, initialPlaying: false, initialViewing: 4
        ) { fixture in
        let backends = HandoffBackendFactory()
        let gate = MobileFinalReceiptGate(holdsFirst: true)
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForPersistedViewing(.init(progress: 0.6, viewing: 5))

        backends.values[0].finishNaturally()
        try await gate.waitForArrivals(1)
        #expect(try await fixture.episodes.record(
            series: fixture.series, season: 1, episode: 1, progress: 1,
            seconds: 2_400, playing: false, expectedViewing: 5
        ))
        #expect(try await fixture.episodes.record(
            series: fixture.series, season: 1, episode: 1, progress: 0.1,
            seconds: 240, playing: false, expectedViewing: 5
        ))
        gate.release()
        try await player.waitForPhase(.superseded)

        let newer = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(newer.viewing == 6 && newer.progress == 0.1 && newer.playing == false)
        #expect(gate.count() == 1, "the newer viewing arrived after the final preflight")
        #expect(await resolver.resolveEpisodes() == [1], "a stale EOF must not request the next episode")
        #expect(player.finalReceiptFailure == nil)
        #expect(!player.finalReceiptRetryAvailable)
        #expect(!player.transportControlsAvailable)
        coordinator.invalidate()
        }
    }

    @Test("an unwatched episode keeps its raw viewing identity when playback resumes", .timeLimit(.minutes(1)))
    func unwatchedEpisodePlaybackUsesRawViewing() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, initialProgress: 1,
            initialSeconds: 2_400, initialPlaying: false, initialViewing: 4
        ) { fixture in
        #expect(try await fixture.episodes.record(
            series: fixture.series, season: 1, episode: 1, progress: 0,
            seconds: 0, playing: false, expectedViewing: 4
        ))
        let raw = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(raw.progress == 0 && raw.viewing == 5)

        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)
        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let player = try #require(coordinator.player)
        #expect(player.persistedViewing == .init(progress: 0, viewing: 5))
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await player.waitForPersistedViewing(.init(progress: 0.6, viewing: 5))

        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(saved.progress == 0.6 && saved.viewing == 5)
        await settle(coordinator)
        }
    }

    @Test("natural EOF reasserts an episode hidden by a newer series reset before Next",
          .timeLimit(.minutes(1)))
    func resetSuppressedEpisodeIsSavedBeforeHandoff() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, initialProgress: 1,
            initialSeconds: 2_400, initialPlaying: false, initialViewing: 4
        ) { fixture in
        let resetAt = Date().addingTimeInterval(60)
        #expect(await fixture.episodes.merge(
            episodes: [], extras: [fixture.series.identifier: TitleExtras(episodesResetAt: resetAt)]
        ))
        let suppressed = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(suppressed.progress == 1 && suppressed.viewing == 4 && suppressed.isSuppressedByReset)

        let gate = MobileFinalReceiptGate()
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )
        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally(publishesProgress: false)
        try await gate.waitForCompletions(1)
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)

        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(!saved.isSuppressedByReset)
        #expect(saved.updatedAt > resetAt)
        #expect(saved.progress == 1 && saved.viewing == 4 && saved.playing == false)
        #expect(gate.count() == 1, "the pre-reset row cannot satisfy the final receipt")
        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        await settle(coordinator)
        }
    }

    @Test("first playback after a reset stamps a missing episode above the reset before Next",
          .timeLimit(.minutes(1)))
    func resetOnlyMissingEpisodeIsSavedBeforeHandoff() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(
            episodeCount: 2, resolver: resolver, includesInitialRow: false
        ) { fixture in
        let resetAt = Date().addingTimeInterval(60)
        #expect(await fixture.episodes.merge(
            episodes: [], extras: [fixture.series.identifier: TitleExtras(episodesResetAt: resetAt)]
        ))
        #expect(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ) == nil)

        let gate = MobileFinalReceiptGate()
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )
        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally(publishesProgress: false)
        try await gate.waitForCompletions(1)
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)

        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(!saved.isSuppressedByReset)
        #expect(saved.updatedAt > resetAt)
        #expect(saved.progress == 1 && saved.viewing == 0 && saved.playing == false)
        #expect(gate.count() == 1)
        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        await settle(coordinator)
        }
    }

    @Test("dismissal during the durable final receipt cannot request or revive the next episode",
          .timeLimit(.minutes(1)))
    func dismissalDuringFinalReceipt() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(holdsFirst: true)
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        try await gate.waitForArrivals(1)
        #expect(await resolver.resolveEpisodes() == [1], "next resolution waits behind the final receipt")

        coordinator.dismissPlayer()
        gate.release()
        try await gate.waitForCompletions(1)
        for _ in 0..<20 { await Task.yield() }
        #expect(coordinator.player == nil)
        #expect(coordinator.phase == .idle)
        #expect(await resolver.resolveEpisodes() == [1])
        #expect(await resolver.prepareEpisodes() == [1])
        #expect(first.finalReceiptFailure == nil)
        }
    }

    @Test("a replacement survives an older final receipt and the old episode never resolves next",
          .timeLimit(.minutes(1)))
    func replacementDuringFinalReceipt() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(holdsFirst: true)
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        try await gate.waitForArrivals(1)

        let movie = item(type: .movie)
        await coordinator.begin(
            item: movie, episode: nil, runtimeMinutes: 90, state: fixture.state,
            library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let replacement = try #require(coordinator.player)
        #expect(replacement.item.identifier == movie.identifier)

        gate.release()
        try await gate.waitForCompletions(1)
        for _ in 0..<20 { await Task.yield() }
        #expect(coordinator.player === replacement, "the old receipt cannot clear the replacement")
        #expect(await resolver.resolveEpisodes() == [1, nil])
        #expect(await resolver.prepareEpisodes() == [1, nil])
        await settle(coordinator)
        }
    }

    @Test("profile authority replacement during the final receipt rejects the stale write and next lookup",
          .timeLimit(.minutes(1)))
    func profileReplacementDuringFinalReceipt() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(holdsFirst: true)
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        // EOF reaches the state monitor before the end-position tick reaches the progress loop, so the final
        // receipt alone owns that position; the late tick must not become an ordinary progress save.
        backends.values[0].finishNaturally(publishesProgress: false)
        try await gate.waitForArrivals(1)
        backends.values[0].advance(to: 2_400, duration: 2_400)

        fixture.state.showPairing()
        gate.release()
        try await gate.waitForCompletions(1)
        for _ in 0..<20 { await Task.yield() }
        #expect(coordinator.player === first, "stale receipt completion cannot clear shared coordinator state")
        #expect(first.phase == .authorityLost)
        #expect(first.finalReceiptFailure == nil)
        #expect(!first.finalReceiptRetryAvailable)
        #expect(await resolver.resolveEpisodes() == [1])
        let saved = await fixture.episodes.selections(for: fixture.series.identifier)
            .first { $0.coord == EpisodeCoord(season: 1, episode: 1) }
        #expect(saved?.progress == 0.5, "the replaced authority cannot commit its held final receipt")
        coordinator.invalidate()
        }
    }

    @Test("paired profile replacement during a held manual receipt becomes authority loss",
          .timeLimit(.minutes(1)))
    func pairedProfileReplacementDuringManualReceipt() async throws {
        let fixture = try await pairedReceiptFixture()
        let finishing = Task { @MainActor in await fixture.player.finish() }
        try await fixture.gate.waitForArrivals(1)

        let switched = await selectPairedProfile(MobileCommandFixture.otherKid, in: fixture.paired)
        #expect(switched == .activated)
        #expect(fixture.paired.metadataAuthorityRevision != fixture.authorityRevision)
        fixture.gate.release()
        #expect(!(await finishing.value))
        #expect(fixture.player.phase == .authorityLost)
        #expect(fixture.player.finalReceiptFailure == nil)
        #expect(!fixture.player.finalReceiptRetryAvailable)
        #expect(!fixture.player.transportControlsAvailable)
    }

    @Test("paired profile replacement during a held natural receipt becomes authority loss",
          .timeLimit(.minutes(1)))
    func pairedProfileReplacementDuringNaturalReceipt() async throws {
        let fixture = try await pairedReceiptFixture()
        fixture.backend.finishNaturally()
        try await fixture.gate.waitForArrivals(1)

        let switched = await selectPairedProfile(MobileCommandFixture.otherKid, in: fixture.paired)
        #expect(switched == .activated)
        #expect(fixture.paired.metadataAuthorityRevision != fixture.authorityRevision)
        fixture.gate.release()
        try await fixture.player.waitForPhase(.authorityLost)
        #expect(fixture.player.finalReceiptFailure == nil)
        #expect(!fixture.player.finalReceiptRetryAvailable)
        #expect(!fixture.player.transportControlsAvailable)
    }

    @Test("duplicate Next while final persistence is held performs one receipt and one next request",
          .timeLimit(.minutes(1)))
    func duplicateNextDuringFinalReceipt() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(holdsFirst: true)
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        try await gate.waitForArrivals(1)
        first.requestNextEpisode()
        first.requestNextEpisode()
        #expect(await resolver.resolveEpisodes() == [1])

        gate.release()
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)
        #expect(gate.count() == 1)
        #expect(await resolver.resolveEpisodes() == [1, 2])
        #expect(await resolver.prepareEpisodes() == [1, 2])
        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        await settle(coordinator)
        }
    }

    @Test("a rejected final receipt stays visible and retry durably saves before advancing",
          .timeLimit(.minutes(1)))
    func rejectedFinalReceiptRecovery() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(decisions: [false, true])
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        // EOF reaches the state monitor before the end-position tick reaches the progress loop, so the final
        // receipt alone owns that position; the late tick must not become an ordinary progress save.
        backends.values[0].finishNaturally(publishesProgress: false)
        try await gate.waitForArrivals(1)
        backends.values[0].advance(to: 2_400, duration: 2_400)
        try await first.waitForFinalReceiptFailure()
        try await backends.values[0].waitUntilIdle()

        #expect(coordinator.player === first)
        #expect(first.finalReceiptFailure?.contains("Try again") == true)
        #expect(MobileLocalization.string(
            try #require(first.finalReceiptFailure), locale: Locale(identifier: "es")
        ) == "No se pudo guardar tu progreso. Inténtalo de nuevo antes de continuar.")
        #expect(first.phase == .retired)
        #expect(!first.transportControlsAvailable)
        #expect(await resolver.resolveEpisodes() == [1])
        let beforeRetry = await fixture.episodes.selections(for: fixture.series.identifier)
            .first { $0.coord == EpisodeCoord(season: 1, episode: 1) }
        #expect(beforeRetry?.progress == 0.5, "a rejected attempt is not a durable receipt")

        first.retryFinalReceipt()
        first.retryFinalReceipt()
        try await gate.waitForArrivals(2)
        try await resolver.waitForResolveCount(2)
        try await backends.waitForCount(2)
        let saved = await fixture.episodes.selections(for: fixture.series.identifier)
            .first { $0.coord == EpisodeCoord(season: 1, episode: 1) }
        #expect(saved?.progress == 1)
        #expect(gate.count() == 2, "duplicate retry taps must share one persistence attempt")
        #expect(first.finalReceiptFailure == nil)
        #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
        await settle(coordinator)
        }
    }

    @Test("a newer release replaces a visible localized receipt failure and stale retry cannot revive it",
          .timeLimit(.minutes(1)))
    func replacementWhileReceiptRecoveryIsVisible() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(decisions: [false, true])
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].finishNaturally()
        try await first.waitForFinalReceiptFailure()

        let replacementItem = item(type: .movie)
        await coordinator.begin(
            item: replacementItem, episode: nil, runtimeMinutes: 90,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let replacement = try #require(coordinator.player)
        #expect(replacement !== first)
        #expect(replacement.item.identifier == replacementItem.identifier)

        first.retryFinalReceipt()
        try await gate.waitForArrivals(2)
        for _ in 0..<50 { await Task.yield() }
        #expect(coordinator.player === replacement,
                "a stale localized recovery must not cover or clear the newer player")
        #expect(coordinator.handoffFailure == nil)
        await settle(coordinator)
        }
    }

    @Test("movie dismissal publishes a lightweight receipt and duplicate retry durably clears it",
          .timeLimit(.minutes(1)))
    // This follows both explicit abandon and a fresh successful retry through the same production coordinator.
    // swiftlint:disable:next function_body_length
    func dismissedMovieReceiptRecovery() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        let title = item(type: .movie)
        let state = MobileAppState(
            secure: InMemorySecureStore(), playbackSources: resolver,
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let gate = MobileFinalReceiptGate(decisions: [false, false, true])
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )
        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 40, state: state, library: library,
            context: MobileContentContext(state: state, library: library)
        )
        await coordinator.choose(resolver.choice)
        let retiredSession = WeakMobilePlayerReference(coordinator.player)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await coordinator.waitForPlayerProgressTime(1_440)

        coordinator.dismissPlayer()
        coordinator.dismissPlayer()
        try await gate.waitForCompletions(1)
        try await coordinator.waitForDismissedReceiptFailure(visible: true)
        try await backends.values[0].waitUntilIdle()
        try await waitForPlaybackState(
            "the dismissed player session to be released",
            observed: { "retained=\(retiredSession.value != nil)" }, until: { retiredSession.value == nil }
        )
        #expect(coordinator.player == nil)
        #expect(retiredSession.value == nil, "recovery retains no player session or backend")
        #expect(coordinator.dismissedFinalReceiptRetryAvailable)
        #expect(MobileLocalization.string(
            try #require(coordinator.dismissedFinalReceiptFailure), locale: Locale(identifier: "sv")
        ) == "Ditt förlopp kunde inte sparas. Försök igen innan du fortsätter.")

        coordinator.abandonDismissedFinalReceipt()
        #expect(coordinator.dismissedFinalReceiptFailure == nil)
        #expect(!coordinator.dismissedFinalReceiptRetryAvailable)
        await coordinator.begin(
            item: title, episode: nil, runtimeMinutes: 40, state: state, library: library,
            context: MobileContentContext(state: state, library: library)
        )
        await coordinator.choose(resolver.choice)
        try await backends.waitForCount(2)
        try await backends.values[1].waitUntilPlaying()
        backends.values[1].advance(to: 1_440, duration: 2_400)
        try await coordinator.waitForPlayerProgressTime(1_440)
        coordinator.dismissPlayer()
        try await gate.waitForCompletions(2)
        try await coordinator.waitForDismissedReceiptFailure(visible: true)

        coordinator.retryDismissedFinalReceipt()
        coordinator.retryDismissedFinalReceipt()
        try await gate.waitForCompletions(3)
        try await coordinator.waitForDismissedReceiptFailure(visible: false)
        let saved = try #require(await library.durableRecord(title.identifier))
        #expect(saved.progress.value == 0.6 && saved.timeSeconds == 1_440 && saved.playing == false)
        #expect(gate.count() == 3, "duplicate close and retry actions each coalesce to one attempt")
    }

    @Test("held episode dismissal retires media and retry cannot disturb replacement playback",
          .timeLimit(.minutes(1)))
    func dismissedEpisodeReceiptSurvivesReplacementPlayback() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(holdsFirst: true, decisions: [false, true])
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )
        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await coordinator.waitForPlayerProgressTime(1_440)
        coordinator.dismissPlayer()
        coordinator.dismissPlayer()
        try await gate.waitForArrivals(1)
        try await backends.values[0].waitUntilIdle()

        let replacementItem = item(type: .movie)
        await coordinator.begin(
            item: replacementItem, episode: nil, runtimeMinutes: 90,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let replacement = try #require(coordinator.player)
        gate.release()
        try await gate.waitForCompletions(1)
        try await coordinator.waitForDismissedReceiptFailure(visible: true)

        coordinator.retryDismissedFinalReceipt()
        coordinator.retryDismissedFinalReceipt()
        try await gate.waitForCompletions(2)
        try await coordinator.waitForDismissedReceiptFailure(visible: false)
        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(saved.progress == 0.6 && saved.seconds == 1_440 && saved.playing == false)
        #expect(coordinator.player === replacement)
        #expect(replacement.transportControlsAvailable)
        #expect(await resolver.resolveEpisodes() == [1, nil], "dismissal recovery never revives episode handoff")
        await settle(coordinator)
        }
    }

    @Test("dismissed receipt retry rejects replacement profile authority", .timeLimit(.minutes(1)))
    func dismissedReceiptRejectsProfileReplacement() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let gate = MobileFinalReceiptGate(holdsFirst: true, decisions: [false, true])
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: backends.make, persistFinalReceipt: gate.persist
        )
        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 40,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        try await backends.values[0].waitUntilPlaying()
        backends.values[0].advance(to: 1_440, duration: 2_400)
        try await coordinator.waitForPlayerProgressTime(1_440)
        coordinator.dismissPlayer()
        try await gate.waitForArrivals(1)

        let beforeReplacement = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))

        fixture.state.showPairing()
        gate.release()
        try await gate.waitForCompletions(1)
        for _ in 0..<50 { await Task.yield() }
        #expect(coordinator.dismissedFinalReceiptFailure == nil)
        #expect(!coordinator.dismissedFinalReceiptRetryAvailable)
        let saved = try #require(await fixture.episodes.playbackReceipt(
            for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
        ))
        #expect(saved.progress == beforeReplacement.progress
                && saved.seconds == beforeReplacement.seconds
                && saved.playing == beforeReplacement.playing
                && saved.viewing == beforeReplacement.viewing,
                "the receipt cannot cross into replacement profile/library authority")
        }
    }

    @Test("paired dismissed receipt retries through durable profile storage", .timeLimit(.minutes(1)))
    func pairedDismissedReceiptRecovery() async throws {
        let fixture = try await pairedReceiptFixture(holdsFirst: false, decisions: [false, true])
        let finished = await fixture.player.finish()
        #expect(!finished)
        let receipt = try #require(fixture.player.dismissedFinalReceipt())
        let first = Task { @MainActor in await receipt.retry() }
        let duplicate = Task { @MainActor in await receipt.retry() }
        let firstOutcome = await first.value
        let duplicateOutcome = await duplicate.value
        #expect(firstOutcome == .accepted)
        #expect(duplicateOutcome == .accepted)
        #expect(fixture.gate.count() == 2)
        let saved = try #require(await fixture.library.durableRecord(fixture.item.identifier))
        #expect(saved.progress.value == 0.6 && saved.timeSeconds == 1_440 && saved.playing == false)
    }

    @Test("duplicate Next is single-flight and dismissal cancels its held source response", .timeLimit(.minutes(1)))
    func manualNextCancellation() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"), heldEpisode: 2)
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        first.requestNextEpisode()
        first.requestNextEpisode()
        try await resolver.waitForResolveCount(2)
        #expect(await resolver.resolveEpisodes() == [1, 2], "two taps must submit one next-episode lookup")

        coordinator.dismissPlayer()
        await resolver.releaseHeld()
        try await resolver.waitUntilHeldReleased()
        try await waitForPlaybackState(
            "the dismissed coordinator to settle idle",
            observed: { "player=\(coordinator.player != nil), phase=\(coordinator.phase)" },
            until: { coordinator.player == nil && coordinator.phase == .idle }
        )
        #expect(coordinator.player == nil)
        #expect(coordinator.phase == .idle)
        #expect(await resolver.prepareEpisodes() == [1],
                "a response released after dismissal must not prepare or revive episode two")
        #expect(backends.values.count == 1)
        }
    }

    @Test("profile replacement during a held next-source retry cannot prepare or publish it",
          .timeLimit(.minutes(1)))
    func profileReplacementDuringNextSourceRetry() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"), heldEpisode: 2)
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let first = try #require(coordinator.player)
        first.requestNextEpisode()
        try await resolver.waitForResolveCount(2)

        fixture.state.showPairing()
        await resolver.releaseHeld()
        try await resolver.waitUntilHeldReleased()
        for _ in 0..<100 { await Task.yield() }

        #expect(coordinator.player === first)
        #expect(coordinator.choices.isEmpty)
        #expect(first.phase == .authorityLost,
                "a retained player must expose the authority change after its held next lookup returns")
        #expect(first.finalReceiptFailure == nil)
        #expect(!first.finalReceiptRetryAvailable)
        #expect(await resolver.prepareEpisodes() == [1],
                "a next-source response cannot cross the replaced profile authority")
        #expect(backends.values.count == 1)
        coordinator.invalidate()
        }
    }

    @Test("obsolete held choose cannot retire a newer player after authority changes",
          .timeLimit(.minutes(1)))
    func obsoleteChooseCannotRetireNewerPlayback() async throws {
        let oldResolver = HandoffResolver(
            choice: source("old-release", "Old release"), heldPreparationEpisode: 2
        )
        try await withEpisodeFixture(episodeCount: 2, resolver: oldResolver) { oldFixture in
        let newerResolver = HandoffResolver(choice: source("new-release", "New release"))
        try await withEpisodeFixture(episodeCount: 1, resolver: newerResolver) { newerFixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: oldFixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: oldFixture.state, library: oldFixture.library, context: oldFixture.context
        )
        await coordinator.choose(oldResolver.choice)
        let oldPlayer = try #require(coordinator.player)
        oldPlayer.requestNextEpisode()
        try await oldResolver.waitUntilPreparationHeld()

        oldFixture.state.showPairing()
        await coordinator.begin(
            item: newerFixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: newerFixture.state, library: newerFixture.library, context: newerFixture.context
        )
        await coordinator.choose(newerResolver.choice)
        let newerPlayer = try #require(coordinator.player)
        try await backends.values.last?.waitUntilPlaying()

        await oldResolver.releaseHeldPreparation()
        try await oldResolver.waitUntilHeldPreparationReleased()
        for _ in 0..<100 { await Task.yield() }

        #expect(coordinator.player === newerPlayer)
        #expect(coordinator.player !== oldPlayer)
        #expect(newerPlayer.phase == .playing)
        #expect(newerPlayer.transportControlsAvailable)
        #expect(backends.values.last?.state == .playing,
                "the old handoff must not stop the newer backend after losing ownership")
        #expect(coordinator.phase == .idle)
        await settle(coordinator)
        }
        }
    }

    @Test("a newer playback survives an older held next-episode response", .timeLimit(.minutes(1)))
    func replacementCancelsManualNext() async throws {
        let resolver = HandoffResolver(choice: source("release", "1080p"), heldEpisode: 2)
        try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
        let backends = HandoffBackendFactory()
        let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

        await coordinator.begin(
            item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: fixture.state, library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        coordinator.player?.requestNextEpisode()
        try await resolver.waitForResolveCount(2)

        let movie = item(type: .movie)
        await coordinator.begin(
            item: movie, episode: nil, runtimeMinutes: 90, state: fixture.state,
            library: fixture.library, context: fixture.context
        )
        await coordinator.choose(resolver.choice)
        let replacement = try #require(coordinator.player)
        await resolver.releaseHeld()
        try await resolver.waitUntilHeldReleased()
        for _ in 0..<100 { await Task.yield() }

        #expect(coordinator.player === replacement)
        #expect(replacement.item.identifier == movie.identifier)
        #expect(coordinator.phase == .idle)
        #expect(await resolver.prepareEpisodes() == [1, nil])
        await settle(coordinator)
        }
    }

    @Test("every next lookup without choices keeps the ended session visible and retries in place",
          .timeLimit(.minutes(1)))
    func failedNextLookupRecovery() async throws {
        for failure in HandoffLookupFailure.allCases {
            let resolver = HandoffResolver(
                choice: source("release", "1080p"),
                oneShotEpisode: 2, oneShotResolution: failure.resolution
            )
            try await withEpisodeFixture(episodeCount: 2, resolver: resolver) { fixture in
            let backends = HandoffBackendFactory()
            let coordinator = MobileNativePlaybackCoordinator(backendFactory: backends.make)

            await coordinator.begin(
                item: fixture.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
                state: fixture.state, library: fixture.library, context: fixture.context
            )
            await coordinator.choose(resolver.choice)
            let first = try #require(coordinator.player)
            first.requestNextEpisode()
            try await resolver.waitForResolveCount(2)
            let message = try await waitForHandoffFailure(coordinator)

            #expect(coordinator.player === first, "\(failure) must keep the ended player visible")
            #expect(message == "Den couldn’t verify whether another episode follows. Try again.")
            #expect(MobileLocalization.string(message, locale: Locale(identifier: "sv"))
                    == "Den kunde inte kontrollera om det finns ett avsnitt till. Försök igen.")
            #expect(first.phase == .retired)
            #expect(!first.transportControlsAvailable)
            #expect(first.handoffRetryAvailable, "\(failure) must expose the production Retry action")
            #expect(!coordinator.isReleasePickerPresented,
                    "\(failure) must use handoff recovery instead of an empty picker")

            first.retryHandoff()
            try await resolver.waitForResolveCount(3)
            try await backends.waitForCount(2)
            #expect(coordinator.player?.episode == EpisodeCoord(season: 1, episode: 2))
            #expect(coordinator.handoffFailure == nil)
            #expect(coordinator.phase == .idle)
            #expect(await resolver.resolveEpisodes() == [1, 2, 2],
                    "\(failure) retry must resolve the exact next episode once")
            #expect(await resolver.prepareEpisodes() == [1, 2],
                    "\(failure) retry must prepare episode 2 exactly once")
            await settle(coordinator)
            }
        }
    }

    @Test("a missing handoff resolver event reports its observed state and releases its waiter")
    func missingHandoffResolverEventIsBounded() async {
        let resolver = HandoffResolver(choice: source("release", "1080p"))
        let started = ContinuousClock.now
        do {
            try await resolver.waitForResolveCount(1, timeout: .milliseconds(20))
            Issue.record("the missing resolver event must time out")
        } catch let failure as HandoffResolver.WaitFailure {
            #expect(failure.expectedCount == 1)
            #expect(failure.resolvedEpisodes.isEmpty)
            #expect(failure.preparedEpisodes.isEmpty)
            #expect(started.duration(to: .now) < .seconds(1))
        } catch {
            Issue.record("unexpected handoff resolver wait error: \(error)")
        }
        #expect(await resolver.pendingResolutionWaiterCount() == 0)
    }

    @Test("finale stays settled and the third unattended advance asks Still Watching", .timeLimit(.minutes(1)))
    func finaleAndStillWatching() async throws {
        let finaleResolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 1, resolver: finaleResolver) { finale in
        let finaleBackends = HandoffBackendFactory()
        let finaleCoordinator = MobileNativePlaybackCoordinator(backendFactory: finaleBackends.make)
        await finaleCoordinator.begin(
            item: finale.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: finale.state, library: finale.library, context: finale.context
        )
        await finaleCoordinator.choose(finaleResolver.choice)
        let finalePlayer = try #require(finaleCoordinator.player)
        try await finaleBackends.values[0].waitUntilPlaying()
        finaleBackends.values[0].finishNaturally()
        try await finalePlayer.waitUntilRetiredAfterCompletion()
        try await finaleBackends.values[0].waitUntilIdle()
        #expect(finaleCoordinator.player === finalePlayer)
        #expect(finaleCoordinator.phase == .idle)
        #expect(finalePlayer.phase == .retired)
        #expect(!finalePlayer.transportControlsAvailable)
        #expect(await finaleResolver.resolveEpisodes() == [1])
        await settle(finaleCoordinator)

        let bingeResolver = HandoffResolver(choice: source("release", "1080p"))
        try await withEpisodeFixture(episodeCount: 4, resolver: bingeResolver) { binge in
        let bingeBackends = HandoffBackendFactory()
        let bingeCoordinator = MobileNativePlaybackCoordinator(backendFactory: bingeBackends.make)
        await bingeCoordinator.begin(
            item: binge.series, episode: EpisodeCoord(season: 1, episode: 1), runtimeMinutes: 45,
            state: binge.state, library: binge.library, context: binge.context
        )
        await bingeCoordinator.choose(bingeResolver.choice)
        for index in 0..<3 {
            try await bingeBackends.waitForCount(index + 1)
            try await bingeBackends.values[index].waitUntilPlaying()
            bingeBackends.values[index].finishNaturally()
            if index < 2 { try await bingeBackends.waitForCount(index + 2) }
        }
        let third = try #require(bingeCoordinator.player)
        try await third.waitUntilStillWatching()
        try await bingeBackends.values[2].waitUntilIdle()
        #expect(third.phase == .retired)
        #expect(!third.transportControlsAvailable)
        #expect(third.episode == EpisodeCoord(season: 1, episode: 3))
        #expect(third.showsStillWatching)
        #expect(await bingeResolver.resolveEpisodes() == [1, 2, 3],
                "the prompt must not resolve episode four before the viewer continues")
        await settle(bingeCoordinator)
        }
        }
    }

    @Test("natural completion generations are claimed once and use an exact final position")
    func naturalCompletionFence() {
        var fence = MobileNativePlayerSession.CompletionFence()
        let zero = fence.claim(0)
        let first = fence.claim(1)
        let duplicate = fence.claim(1)
        let replay = fence.claim(2)
        #expect(!zero)
        #expect(first)
        #expect(!duplicate)
        #expect(replay, "replaying the same item may complete as a second viewing")
        #expect(MobileNativePlayerSession.completionSeconds(
            itemDuration: 2_700, progressDuration: 2_699.8, progressTime: 2_699.7
        ) == 2_700)
        #expect(MobileNativePlayerSession.completionSeconds(
            itemDuration: .nan, progressDuration: 0, progressTime: 1_234
        ) == 1_234)
    }

    @Test("synced language preferences choose exact or base-language tracks")
    func preferredTrackSelection() {
        let audio = [
            track(0, .audio, "English", "en"),
            track(1, .audio, "Español", "es-419"),
        ]
        let subtitles = [
            track(2, .subtitle, "English CC", "en-US"),
            track(3, .subtitle, "Español", "es"),
        ]
        let selection = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: audio, subtitleTracks: subtitles,
            preferences: PairedPlaybackPreferences(
                preferredAudioLanguage: "es", subtitlePreference: .language("en")
            )
        )
        #expect(selection.audioTrackID == 1)
        #expect(selection.subtitle == .track(2))

        let regionalFallback = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: audio, subtitleTracks: subtitles,
            preferences: PairedPlaybackPreferences(subtitlePreference: .language("es-419"))
        )
        #expect(regionalFallback.subtitle == .track(3),
                "exact native rendition setup must retain base-language matching fallback")

        let automaticSwedish = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: audio,
            subtitleTracks: subtitles + [track(4, .subtitle, "Svenska", "sv")],
            preferences: PairedPlaybackPreferences(interfaceLanguage: .swedish),
            viewerLanguages: ["en-US"]
        )
        #expect(automaticSwedish.audioTrackID == nil, "interface language never chooses a dub")
        #expect(automaticSwedish.subtitle == .track(4), "Automatic follows the profile UI language")
        #expect(MobileNativePlayerSession.nativeSubtitleLanguages(
            for: PairedPlaybackPreferences(interfaceLanguage: .swedish)
        ) == ["sv"], "a non-first Swedish track must become Aether's native rendition zero")
        #expect(MobileNativePlayerSession.nativeSubtitleLanguages(
            for: PairedPlaybackPreferences(subtitlePreference: .language("es-419"))
        ) == ["es-419"])
        #expect(MobileNativePlayerSession.nativeSubtitleLanguages(
            for: PairedPlaybackPreferences(subtitlePreference: .off)
        ).isEmpty, "explicit Off must not prepare an unrelated default language")
    }

    @Test("audio follows den-core's shared pick, as on the Apple TV")
    func sharedAudioPick() {
        let pick = { (audio: [MediaTrack], preferences: PairedPlaybackPreferences?, original: String?) in
            MobileNativePlayerSession.initialTrackSelection(
                audioTracks: audio, subtitleTracks: [], preferences: preferences, originalLanguage: original
            ).audioTrackID
        }
        // den-hearth#286: Italian tagged and flagged default, the English track untagged.
        let italianFirst = [
            MediaTrack(id: 0, kind: .audio, label: "Italiano", languageCode: "ita", isDefault: true),
            MediaTrack(id: 1, kind: .audio, label: "Audio 2", languageCode: nil),
        ]
        #expect(pick(italianFirst, PairedPlaybackPreferences(preferredAudioLanguage: "en"), nil) == 1,
                "an untagged track beats one tagged with an unwanted language")
        #expect(pick(italianFirst, nil, "it") == 0, "with no preference, the title's original language")
        #expect(pick([italianFirst[0], MediaTrack(id: 2, kind: .audio, label: "Français", languageCode: "fre")],
                     PairedPlaybackPreferences(preferredAudioLanguage: "en"), nil) == nil,
                "a container default is left to the player")
        let english = [
            MediaTrack(id: 0, kind: .audio, label: "English stereo", languageCode: "en", isDefault: true, channels: 2),
            MediaTrack(id: 1, kind: .audio, label: "Commentary", languageCode: "en", isCommentary: true, channels: 6),
            MediaTrack(id: 2, kind: .audio, label: "English 5.1", languageCode: "en", channels: 6),
        ]
        #expect(pick(english, PairedPlaybackPreferences(preferredAudioLanguage: "en"), nil) == 2,
                "the surround main mix over its default stereo downmix, never the commentary")
    }

    @Test("a reload restores the kept audio language, and unlabelled audio is heard as the original")
    func keptAudioAndUnlabelledOriginal() {
        let audio = [
            MediaTrack(id: 0, kind: .audio, label: "Italiano", languageCode: "ita", isDefault: true),
            MediaTrack(id: 1, kind: .audio, label: "English", languageCode: "eng"),
        ]
        let kept = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: audio, subtitleTracks: [], preferences: PairedPlaybackPreferences(),
            originalLanguage: "it", keptAudioLanguage: "en"
        )
        #expect(kept.audioTrackID == 1, "the language being heard outlives the release switch")
        #expect(kept.keepsAudioLanguage)

        let untagged = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: [MediaTrack(id: 0, kind: .audio, label: "Audio", languageCode: nil)],
            subtitleTracks: [track(1, .subtitle, "English", "en")],
            preferences: PairedPlaybackPreferences(), originalLanguage: "he"
        )
        #expect(untagged.subtitle == .track(1), "a Hebrew film with untagged audio gets English subtitles")
    }

    @Test("late track inventories update the picker and never replace explicit choices")
    func lateTrackInventoriesPreserveSelectionOwnership() async throws {
        let fixture = try await pairedReceiptFixture(preferences: PairedPlaybackPreferences(
            preferredAudioLanguage: "es", subtitlePreference: .language("en")
        ))
        let englishAudio = track(10, .audio, "English", "en")
        let spanishAudio = track(11, .audio, "Español", "es")
        let englishSubtitle = track(20, .subtitle, "English", "en")
        fixture.backend.publishTracks(audio: [englishAudio, spanishAudio], subtitles: [englishSubtitle])
        try await fixture.player.waitForTrackCounts(audio: 2, subtitles: 1)

        #expect(fixture.player.selectedAudioTrackID == spanishAudio.id,
                "a preferred track published after load still owns the initial default")
        #expect(fixture.player.selectedSubtitleTrackID == englishSubtitle.id)
        fixture.player.select(englishAudio)
        fixture.player.turnSubtitlesOff()

        fixture.backend.publishTracks(
            audio: [englishAudio, spanishAudio, track(12, .audio, "Español 5.1", "es")],
            subtitles: [englishSubtitle, track(21, .subtitle, "English CC", "en")]
        )
        try await fixture.player.waitForTrackCounts(audio: 3, subtitles: 2)
        #expect(fixture.player.selectedAudioTrackID == englishAudio.id)
        #expect(fixture.player.subtitlesAreOff)
        #expect(fixture.player.selectedSubtitleTrackID == nil,
                "late defaults must not replace an explicit Off choice")
        fixture.player.stopWithoutSaving()
    }

    @Test("a replaced source cannot publish its late track inventory")
    func replacedSourceCannotPublishTracks() async throws {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let firstChoice = source("late-first", "First")
        let firstCandidate = StreamCandidate(
            id: firstChoice.id, origin: .addon, url: URL(string: "https://media.example/first.mkv")!,
            title: firstChoice.label, container: .mkv
        )
        let secondCandidate = StreamCandidate(
            id: "late-second", origin: .addon, url: URL(string: "https://media.example/second.mkv")!,
            title: "Second", container: .mkv
        )
        let first = HandoffPlaybackBackend()
        let second = HandoffPlaybackBackend()
        let backend = MobilePlaybackBackend(implementation: first, replacementFactory: { candidate in
            candidate.id == firstCandidate.id ? first : second
        })
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(
                choice: firstChoice,
                candidates: [.init(stream: firstCandidate), .init(stream: secondCandidate)]
            ),
            item: MediaItem(
                identifier: MediaIdentifier(799_000_001, .movie), title: "Track replacement", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
            ),
            episode: nil, startAt: 0, state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: preferences, backend: backend, persistProgressReceipt: { _ in false }
        )
        try await first.waitUntilPlaying()
        first.fail("replace this source")
        try await second.waitUntilPlaying()
        let current = track(30, .audio, "Current", "en")
        second.publishTracks(audio: [current], subtitles: [])
        try await waitForPlaybackState(
            "the current source's audio inventory", observed: { "\(player.audioTracks.map(\.id))" },
            until: { player.audioTracks == [current] }
        )

        first.publishTracks(audio: [track(31, .audio, "Retired", "sv")], subtitles: [])
        await Task.yield()
        #expect(player.audioTracks == [current])
        player.stopWithoutSaving()
    }

    @Test("prefetch identity follows the candidate actually playing after fallback")
    func prefetchUsesFallbackCandidateGroup() async throws {
        let command = try await MobileCommandFixture.open()
        defer { command.close() }
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences = try #require(paired.playbackPreferences)
        let choice = source("same-label-a", "Same label")
        let firstCandidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.example/first.mkv")!,
            title: choice.label, container: .mkv
        )
        let fallbackCandidate = StreamCandidate(
            id: "same-label-b", origin: .addon, url: URL(string: "https://media.example/fallback.mkv")!,
            title: choice.label, container: .mkv
        )
        let first = HandoffPlaybackBackend(initialProgress: .init(time: 2_219, duration: 2_400))
        let fallback = HandoffPlaybackBackend(initialProgress: .init(time: 2_221, duration: 2_400))
        let groups = PrefetchGroupRecorder()
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: [
                .init(stream: firstCandidate, bingeGroup: "first-family"),
                .init(stream: fallbackCandidate, bingeGroup: "fallback-family"),
            ]),
            item: item(type: .tv), episode: EpisodeCoord(season: 1, episode: 1), startAt: 0,
            state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: preferences,
            backend: MobilePlaybackBackend(implementation: first, replacementFactory: { candidate in
                candidate.id == firstCandidate.id ? first : fallback
            }),
            persistProgressReceipt: { _ in false },
            onPrefetchWindow: { eligible, group in
                if eligible { Task { await groups.append(group) } }
            }
        )
        try await first.waitUntilPlaying()
        first.fail("replace this source")
        try await fallback.waitUntilPlaying()
        try await groups.waitForCount(1)
        #expect(await groups.values() == ["fallback-family"])
        player.stopWithoutSaving()
    }

    @Test("an automatic pick heard only in a foreign language moves on to the next release, as on the Apple TV",
          .timeLimit(.minutes(1)))
    func foreignOnlyAudioMovesOn() async throws {
        let command = try await MobileCommandFixture.open()
        defer { command.close() }
        let fixture = try foreignAudioPlayer(command, firstReleaseIsViewers: false)
        let player = fixture.player, first = fixture.first, second = fixture.second
        try await first.waitUntilPlaying()
        // Two dubs on an English film, neither of them wanted.
        first.publishTracks(audio: [track(40, .audio, "Русский", "ru"), track(41, .audio, "Українська", "uk")],
                            subtitles: [])
        try await second.waitUntilPlaying()
        #expect(second.loadCount == 1)
        player.stopWithoutSaving()
    }

    @Test("a release the viewer chose plays on whatever its audio", .timeLimit(.minutes(1)))
    func viewersForeignAudioReleaseStays() async throws {
        let command = try await MobileCommandFixture.open()
        defer { command.close() }
        let fixture = try foreignAudioPlayer(command, firstReleaseIsViewers: true)
        let player = fixture.player, first = fixture.first, second = fixture.second
        try await first.waitUntilPlaying()
        first.publishTracks(audio: [track(40, .audio, "Русский", "ru")], subtitles: [])
        try await waitForPlaybackState(
            "the first release's audio judged", observed: { "judged=\(player.foreignAudioJudged)" },
            until: { player.foreignAudioJudged }
        )
        #expect(second.loadCount == 0)
        player.stopWithoutSaving()
    }

    @Test("a release with a track in the title's own language plays on", .timeLimit(.minutes(1)))
    func originalLanguageAudioStays() async throws {
        let command = try await MobileCommandFixture.open()
        defer { command.close() }
        let fixture = try foreignAudioPlayer(command, firstReleaseIsViewers: false)
        let player = fixture.player, first = fixture.first, second = fixture.second
        try await first.waitUntilPlaying()
        first.publishTracks(audio: [track(40, .audio, "Русский", "ru"), track(41, .audio, "English", "en")],
                            subtitles: [])
        try await waitForPlaybackState(
            "the first release's audio judged", observed: { "judged=\(player.foreignAudioJudged)" },
            until: { player.foreignAudioJudged }
        )
        #expect(second.loadCount == 0)
        player.stopWithoutSaving()
    }

    private struct ForeignAudioFixture {
        let player: MobileNativePlayerSession
        let first: HandoffPlaybackBackend
        let second: HandoffPlaybackBackend
    }

    /// An English film with two releases, the first opening automatically unless `firstReleaseIsViewers`.
    private func foreignAudioPlayer(
        _ command: MobileCommandFixture, firstReleaseIsViewers: Bool
    ) throws -> ForeignAudioFixture {
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let choice = source("foreign-first", "First")
        let firstCandidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.example/first.mkv")!,
            title: choice.label, container: .mkv
        )
        let secondCandidate = StreamCandidate(
            id: "foreign-second", origin: .addon, url: URL(string: "https://media.example/second.mkv")!,
            title: "Second", container: .mkv
        )
        let first = HandoffPlaybackBackend()
        let second = HandoffPlaybackBackend()
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: [.init(stream: firstCandidate),
                                                                  .init(stream: secondCandidate)]),
            item: item(type: .movie, originalLanguage: "en"), episode: nil, startAt: 0,
            state: command.state, library: library,
            context: MobileContentContext(state: command.state, library: library),
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: PairedPlaybackPreferences(), firstReleaseIsViewers: firstReleaseIsViewers,
            backend: MobilePlaybackBackend(implementation: first, replacementFactory: { candidate in
                candidate.id == firstCandidate.id ? first : second
            }),
            persistProgressReceipt: { _ in false }
        )
        return ForeignAudioFixture(player: player, first: first, second: second)
    }

    @Test("automatic matching uses the shared role-aware subtitle ranking")
    func roleAwareSubtitleSelection() {
        let tracks = [
            MediaTrack(id: 0, kind: .subtitle, label: "English forced", languageCode: "en", isForced: true),
            MediaTrack(id: 1, kind: .subtitle, label: "English", languageCode: "en"),
            MediaTrack(id: 2, kind: .subtitle, label: "English commentary", languageCode: "en", isCommentary: true),
        ]
        #expect(TrackSelection.preferred(tracks, language: "en")?.id == 1)
    }

    @Test("mobile applies the shared embedded-versus-external dub policy")
    func sharedSubtitlePolicy() {
        let audio = [track(0, .audio, "English dub", "en")]
        let embedded = [track(1, .subtitle, "English full", "en")]
        let external = [MobileExternalSubtitle(
            id: "partial", language: "en", detail: nil, isPartial: true, hashMatch: true
        )]
        let selection = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: audio, subtitleTracks: embedded,
            preferences: PairedPlaybackPreferences(subtitlePreference: .language("en")),
            externalSubtitles: external, originalLanguage: "he", viewerLanguages: ["en-US"]
        )
        #expect(selection.subtitle == .external("partial"))
    }

    @Test("explicit subtitle Off and missing explicit languages fail closed")
    func explicitSubtitleSelection() {
        let subtitles = [track(2, .subtitle, "English CC", "en-US")]
        let off = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: [], subtitleTracks: subtitles,
            preferences: PairedPlaybackPreferences(subtitlePreference: .off)
        )
        let unavailableLanguage = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: [], subtitleTracks: subtitles,
            preferences: PairedPlaybackPreferences(subtitlePreference: .language("ja"))
        )
        let automatic = MobileNativePlayerSession.initialTrackSelection(
            audioTracks: [], subtitleTracks: subtitles, preferences: nil
        )
        #expect(off.subtitle == .off)
        #expect(unavailableLanguage.subtitle == .off)
        #expect(automatic.subtitle == .automatic)
    }

    @Test("subtitle visibility canonicalizes codes and caps each language")
    func visibleSubtitlePreferences() {
        let tracks = [
            track(0, .subtitle, "English", "eng"),
            track(1, .subtitle, "English CC", "en-US"),
            track(2, .subtitle, "Español", "spa"),
        ]
        let visible = MobileNativePlayerSession.visibleSubtitleTracks(
            tracks,
            preferences: PairedPlaybackPreferences(
                shownSubtitleLanguages: ["en"], maxSubtitlesPerLanguage: 1
            )
        )
        #expect(visible.map(\.id) == [0])
        let external = MobileNativePlayerSession.visibleExternalSubtitles(
            [
                MobileExternalSubtitle(id: "en-1", language: "eng", detail: nil),
                MobileExternalSubtitle(id: "es-1", language: "spa", detail: nil),
            ],
            embedded: visible,
            preferences: PairedPlaybackPreferences(
                shownSubtitleLanguages: ["en", "es"], maxSubtitlesPerLanguage: 1
            )
        )
        #expect(external.map(\.id) == ["en-1", "es-1"], "embedded and external inventories have separate caps")

        let unknown = MobileNativePlayerSession.visibleSubtitleTracks(
            [track(4, .subtitle, "Unknown", nil)],
            preferences: PairedPlaybackPreferences(shownSubtitleLanguages: ["en"], maxSubtitlesPerLanguage: 1)
        )
        #expect(unknown.map(\.id) == [4], "untagged tracks cannot be positively excluded by a language filter")
    }

    @Test("signed extensionless streams route from validated container hints")
    func extensionlessContainerHint() {
        var metadata = StreamMetadata()
        metadata.container = "hls"
        let stream = AddonStream(
            id: "opaque", url: URL(string: "https://media.example/signed?token=secret")!,
            title: "HLS", behaviorHints: .none
        )
        #expect(MobileAddonCapabilityBridge.container(metadata: metadata, stream: stream) == .hls)
        #expect(MobileAddonCapabilityBridge.container(metadata: StreamMetadata(), stream: stream) == .unknown)
        let opaque = StreamCandidate(
            id: "opaque", origin: .addon, url: stream.url, title: stream.title, container: .unknown
        )
        let explicitMKV = StreamCandidate(
            id: "mkv", origin: .addon, url: stream.url, title: stream.title, container: .mkv
        )
        #expect(MobileAddonCapabilityBridge.isMobilePlayable(opaque),
                "AVPlayer must be allowed to probe an extensionless signed response")
        #expect(MobileAddonCapabilityBridge.isMobilePlayable(explicitMKV),
                "iPhone and iPad share Apple TV's universal player for explicit MKV releases")
        let dolbyVisionMP4 = StreamCandidate(
            id: "dv", origin: .addon, url: stream.url, title: "Dolby Vision", container: .mp4,
            videoCodec: .hevc
        )
        #expect(MobilePlaybackBackend.playbackEngine(for: dolbyVisionMP4) == .universal)
        #expect(MobilePlaybackBackend.playbackEngine(for: explicitMKV) == .universal,
                "mobile must not split native-looking releases away from Apple TV's AetherEngine path")
    }

    @Test("release rows make no PiP or AirPlay promise before a route exists")
    func sourcePickerUsesNeutralPlaybackCopy() {
        #expect(MobileSourcePicker.playbackCapabilityLabel == "Playback")
        #expect(!MobileSourcePicker.playbackCapabilityLabel.localizedCaseInsensitiveContains("PiP"))
        #expect(!MobileSourcePicker.playbackCapabilityLabel.localizedCaseInsensitiveContains("AirPlay"))
    }

    @Test("a playback plan walks only forward through ready Apple-compatible releases")
    func orderedFallbackCandidates() {
        let candidates = [
            planCandidate("selected", ready: true),
            planCandidate("uncached", ready: false),
            planCandidate("fallback", ready: true),
        ]
        let plan = MobilePlaybackPlan(choice: source("selected", "Selected"), candidates: candidates)
        #expect(plan.candidate.id == "selected")
        #expect(plan.candidates.map(\.stream.id) == ["selected", "uncached", "fallback"])
        let next = PlaybackFallback.nextReadyIndex(
            after: 0, isReady: { plan.candidates[$0].isReady }, count: plan.candidates.count
        )
        #expect(next == 2)
        #expect(next.map { plan.candidates[$0].stream.id } == "fallback")
        if let next {
            #expect(PlaybackFallback.nextReadyIndex(
                after: next, isReady: { plan.candidates[$0].isReady }, count: plan.candidates.count
            ) == nil)
        }
    }

    @Test("routine preference refresh retains playback but Kid authority revision revokes it")
    func sameKidRevisionFence() {
        #expect(PlaybackSession.retainsAuthority(
            expectedRevision: 7, currentRevision: 7
        ))
        #expect(!PlaybackSession.retainsAuthority(
            expectedRevision: 7, currentRevision: 8
        ))
    }

    private func localBridgeCoordinator(
        http: MobileFreshHTTP,
        backendFactory: @escaping @MainActor () -> MobilePlaybackBackend = { MobilePlaybackBackend() }
    ) async throws -> MobileFreshCoordinatorRig {
        let secure = InMemorySecureStore()
        let manifests = try JSONEncoder().encode([MobileFreshHTTP.manifest.absoluteString])
        try #require(secure.set(String(decoding: manifests, as: UTF8.self), for: .mobileLocalAddonManifestURLs))
        let store = MobileLocalAddonStore(secure: secure)
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let authority = MobileFreshAuthorityBox()
        let resolver = LocalMobilePlaybackSourceResolver(
            store: store, bridge: bridge, idSource: MobileFreshIDSource(),
            currentAuthority: { authority.value }
        )
        let state = MobileAppState(secure: secure, playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        authority.value = state.playbackSourceAuthority(for: context)
        bridge.activateCacheWarmScope(authority.value)
        return MobileFreshCoordinatorRig(
            state: state, library: library, context: context,
            coordinator: MobileNativePlaybackCoordinator(backendFactory: backendFactory), title: item(type: .movie)
        )
    }

    private func assertHeldWarmReplacement(
        old: MobilePlaybackSourceAuthority, replacement: MobilePlaybackSourceAuthority
    ) async throws {
        let http = MobileFreshHTTP(
            plain: [.streams("old"), .streams("new")],
            fresh: [.streams("old"), .streams("new")], heldWarmCount: 1
        )
        let bridge = MobileAddonCapabilityBridge(
            approvals: PairedAddonApprovalStore(secure: InMemorySecureStore()),
            http: http, manifestHTTP: http, routes: managedRoutes()
        )
        let idSource = MobileFreshIDSource()
        bridge.activateCacheWarmScope(old)
        let first = try #require(await bridge.resolve(
            MobilePlaybackSourceRequest(item: item(type: .movie), episode: nil, fresh: true, authority: old),
            idSource: idSource, authorizedManifests: [MobileFreshHTTP.manifest]
        ))
        bridge.ownCacheWarm(first, authority: old)
        try await http.waitForHeldWarm()

        bridge.activateCacheWarmScope(replacement)
        try await http.waitForCancelledWarm()
        let second = try #require(await bridge.resolve(
            MobilePlaybackSourceRequest(
                item: item(type: .movie), episode: nil, fresh: true, authority: replacement
            ), idSource: idSource, authorizedManifests: [MobileFreshHTTP.manifest]
        ))
        bridge.ownCacheWarm(second, authority: replacement)
        try await http.waitForPlainRequests(2)
        let counts = await http.counts()
        #expect(counts.cancelledWarm == 1)
        #expect(counts.fresh == 2)
        #expect(counts.plain == 2)
    }

    private func item(type: MediaType, originalLanguage: String? = nil) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(42, type), title: "Example", overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil,
                  originalLanguage: originalLanguage)
    }

    private func source(_ id: String, _ label: String) -> MobilePlaybackSource {
        MobilePlaybackSource(id: id, label: label)
    }

    private func track(_ id: Int, _ kind: MediaTrack.Kind, _ label: String,
                       _ language: String?) -> MediaTrack {
        MediaTrack(id: id, kind: kind, label: label, languageCode: language)
    }

    private func planCandidate(_ id: String, ready: Bool) -> MobilePlaybackPlan.Candidate {
        MobilePlaybackPlan.Candidate(
            stream: StreamCandidate(
                id: id, origin: .addon, url: URL(string: "https://media.example/\(id).mp4")!,
                title: id, container: .mp4
            ),
            isReady: ready
        )
    }

    private func rankedStream(_ title: String, language: String) -> RankedStream {
        var metadata = StreamMetadata()
        metadata.wasProbed = true
        metadata.audioLanguages = [language]
        return RankedStream(
            stream: AddonStream(
                id: language, url: URL(string: "https://media.example/\(language).mp4")!,
                title: title, behaviorHints: .none
            ),
            metadata: metadata
        )
    }

    private func withEpisodeFixture(
        episodeCount: Int, resolver: HandoffResolver, includesShape: Bool = true,
        crossesSeason: Bool = false,
        includesSequentialRow: Bool = true, initialProgress: Double = 0.5,
        initialSeconds: Double = 1_200, initialPlaying: Bool = true, initialViewing: Int = 0,
        includesInitialRow: Bool = true,
        operation: @MainActor (EpisodeHandoffFixture) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-mobile-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let retainedStore = WeakEpisodeLibraryReference()
        let configuration = EpisodeHandoffConfiguration(
            episodeCount: episodeCount, crossesSeason: crossesSeason, resolver: resolver,
            includesShape: includesShape, includesSequentialRow: includesSequentialRow,
            initialProgress: initialProgress, initialSeconds: initialSeconds,
            initialPlaying: initialPlaying, initialViewing: initialViewing,
            includesInitialRow: includesInitialRow
        )
        let result = await runEpisodeFixture(
            root: root, configuration: configuration,
            retainedStore: retainedStore, operation: operation
        )
        try await removeEpisodeFixtureRoot(root, afterReleasing: retainedStore)
        try result.get()
    }

    private func runEpisodeFixture(
        root: URL, configuration: EpisodeHandoffConfiguration, retainedStore: WeakEpisodeLibraryReference,
        operation: @MainActor (EpisodeHandoffFixture) async throws -> Void
    ) async -> Result<Void, Error> {
        do {
            let fixture = try await episodeFixture(root: root, configuration: configuration)
            retainedStore.value = fixture.episodes
            defer { fixture.episodes.setRuntimeActive(false) }
            try await operation(fixture)
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    private func episodeFixture(
        root: URL, configuration: EpisodeHandoffConfiguration
    ) async throws -> EpisodeHandoffFixture {
        let episodes = try EpisodeLibraryModel(
            path: root.appendingPathComponent("episodes.sqlite").path, deviceID: "handofftest0001"
        )
        let series = item(type: .tv)
        let detail = episodeDetail(
            series, episodeCount: configuration.episodeCount, crossesSeason: configuration.crossesSeason
        )
        if configuration.includesShape {
            try await episodes.note(detail)
        } else if configuration.includesSequentialRow, configuration.episodeCount > 1 {
            _ = try await episodes.record(
                series: series, season: 1, episode: 2, progress: 0, seconds: 0, playing: false
            )
        }
        if configuration.includesInitialRow, configuration.initialViewing > 0 {
            _ = try await episodes.record(
                series: series, season: 1, episode: 1, progress: 1,
                seconds: configuration.initialSeconds, playing: false
            )
            for _ in 0..<configuration.initialViewing {
                _ = try await episodes.record(
                    series: series, season: 1, episode: 1, progress: 0.5,
                    seconds: configuration.initialSeconds / 2, playing: false
                )
                _ = try await episodes.record(
                    series: series, season: 1, episode: 1, progress: 1,
                    seconds: configuration.initialSeconds, playing: false
                )
            }
        }
        if configuration.includesInitialRow {
            _ = try await episodes.record(
                series: series, season: 1, episode: 1, progress: configuration.initialProgress,
                seconds: configuration.initialSeconds, playing: configuration.initialPlaying
            )
        }
        let state = MobileAppState(
            secure: InMemorySecureStore(), addonHTTP: MobileValidManifestHTTP(),
            playbackSources: configuration.resolver,
            testingLibrarySeed: [LibraryRecord(
                id: series.identifier, status: .watchlist, addedAt: Date(), title: series.title, at: Date()
            )],
            testingEpisodes: episodes
        )
        let library = try #require(state.library)
        return EpisodeHandoffFixture(
            episodes: episodes, state: state, library: library,
            context: MobileContentContext(state: state, library: library), series: series
        )
    }

    private func taskRetainingEpisodeStore(
        at root: URL, observedBy retainedStore: WeakEpisodeLibraryReference,
        gate: EpisodeFixtureTaskGate
    ) throws -> Task<Void, Never> {
        let episodes = try EpisodeLibraryModel(
            path: root.appendingPathComponent("episodes.sqlite").path, deviceID: "retainedtask0001"
        )
        retainedStore.value = episodes
        return Task {
            await gate.hold()
            _ = await episodes.revision()
        }
    }

    private func episodeDetail(_ series: MediaItem, episodeCount: Int, crossesSeason: Bool = false) -> MediaDetail {
        let seasons = if crossesSeason {
            [
                Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                       posterPath: nil, episodeCount: 1, airDate: nil),
                Season(id: TMDBID(2), seasonNumber: 2, name: "Season 2", overview: "",
                       posterPath: nil, episodeCount: 1, airDate: nil),
            ]
        } else {
            [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                    posterPath: nil, episodeCount: episodeCount, airDate: nil)]
        }
        return MediaDetail(
            identifier: series.identifier, title: series.title, overview: "", tagline: nil,
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil, genres: [], runtime: 45,
            status: nil, homepage: nil,
            seasons: seasons,
            lastEpisodeToAir: crossesSeason
                ? EpisodeCoord(season: 2, episode: 1)
                : EpisodeCoord(season: 1, episode: episodeCount)
        )
    }

    private func pairedReceiptFixture(
        holdsFirst: Bool = true, decisions: [Bool] = [true],
        preferences suppliedPreferences: PairedPlaybackPreferences? = nil
    ) async throws -> PairedReceiptFixture {
        let command = try await MobileCommandFixture.open()
        let paired = try #require(command.state.pairedLibrarySession)
        let library = try #require(paired.library)
        let preferences: PairedPlaybackPreferences
        if let suppliedPreferences {
            preferences = suppliedPreferences
        } else {
            preferences = try #require(paired.playbackPreferences)
        }
        let context = MobileContentContext(state: command.state, library: library)
        let choice = source("paired-receipt", "Paired receipt")
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.example/paired.mp4")!,
            title: choice.label, container: .mp4
        )
        let backend = HandoffPlaybackBackend()
        let gate = MobileFinalReceiptGate(holdsFirst: holdsFirst, decisions: decisions)
        let receiptItem = MediaItem(
            identifier: MediaIdentifier(Int.random(in: 700_000_000...799_999_999), .movie),
            title: "Receipt authority fixture", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let player = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidate: candidate),
            item: receiptItem, episode: nil, startAt: 0,
            state: command.state, library: library, context: context,
            session: paired, metadataAuthorityRevision: paired.metadataAuthorityRevision,
            preferences: preferences,
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistFinalReceipt: gate.persist, persistProgressReceipt: { _ in false }
        )
        try await backend.waitUntilPlaying()
        backend.advance(to: 1_440, duration: 2_400)
        try await waitForPlaybackState(
            "player progress to reach 1440 s", observed: { player.waitDescription },
            until: { player.progress.time >= 1_440 }
        )
        return PairedReceiptFixture(
            player: player, backend: backend, gate: gate, library: library,
            item: receiptItem, paired: paired,
            authorityRevision: paired.metadataAuthorityRevision
        )
    }

    private func selectPairedProfile(
        _ id: ProfileDirectory.ProfileID, in session: PairedLibrarySession
    ) async -> PairedLibrarySession.ProfileSelectionResult {
        for _ in 0..<100 {
            let result = await session.selectProfile(id)
            if result != .busy { return result }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return .busy
    }

    private func waitForHandoffFailure(
        _ coordinator: MobileNativePlaybackCoordinator, timeout: Duration = .seconds(2)
    ) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if let message = coordinator.handoffFailure { return message }
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(5))
        }
        throw HandoffCoordinatorWaitFailure(
            timeout: timeout, phase: coordinator.phase, choices: coordinator.choices.count,
            pickerPresented: coordinator.isReleasePickerPresented, playerPhase: coordinator.player?.phase
        )
    }

    private func settle(_ coordinator: MobileNativePlaybackCoordinator) async {
        await coordinator.player?.finish()
        coordinator.invalidate()
    }

    private func waitForSourceRefresh(_ coordinator: MobileNativePlaybackCoordinator) async throws {
        try await waitForPlaybackState(
            "the source refresh to finish resolving", observed: { "phase=\(coordinator.phase)" },
            until: { coordinator.phase != .resolving }
        )
    }

    private func waitForEpisodeOnePlaying(_ fixture: EpisodeHandoffFixture) async throws {
        func episodeOnePlaying() async -> Bool? {
            await fixture.episodes.selections(for: fixture.series.identifier)
                .first { $0.coord == EpisodeCoord(season: 1, episode: 1) }?.playing
        }
        try await waitForPlaybackState(
            "episode 1 to be stored as playing",
            observed: { "playing=\(String(describing: await episodeOnePlaying()))" },
            until: { await episodeOnePlaying() == true }
        )
    }

    private func waitForEpisodeOneReceiptViewing(_ fixture: EpisodeHandoffFixture, _ viewing: Int) async throws {
        func receiptViewing() async -> Int? {
            await fixture.episodes.playbackReceipt(
                for: fixture.series.identifier, coord: EpisodeCoord(season: 1, episode: 1)
            )?.viewing
        }
        try await waitForPlaybackState(
            "the episode 1 receipt to enter viewing \(viewing)",
            observed: { "viewing=\(String(describing: await receiptViewing()))" },
            until: { await receiptViewing() == viewing }
        )
    }

    @Test("a held picker lookup turns slow, stops at the deadline with Retry, and Retry asks exactly once more",
          .timeLimit(.minutes(1)))
    func pickerLookupDeadlineAndRetry() async throws {
        let resolver = HeldCountingResolver()
        let clock = ManualSourceClock()
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        coordinator.sourceWaitTimer = SourceWaitTimer(sleep: clock.sleep, jitter: { 0 })

        let open = Task {
            await coordinator.begin(item: item(type: .movie), episode: nil, runtimeMinutes: 90, state: state,
                                    library: library, context: context)
        }
        try await resolver.waitForAsked(1)
        try await clock.waitForSleepers()
        #expect(coordinator.sourceWait == .loading)
        clock.advance(by: 5)
        try await waitForPlaybackState(
            "the source wait to turn slow", observed: { "sourceWait=\(String(describing: coordinator.sourceWait))" },
            until: { coordinator.sourceWait == .slow }
        )
        #expect(coordinator.phase == .resolving)
        try await clock.waitForSleepers()
        clock.advance(by: 15)
        await open.value
        #expect(coordinator.phase == .choosing)
        #expect(coordinator.sourceNotice == .failed(MobileSourceMessages.deadline))
        #expect(coordinator.sourceWait == nil)
        // The lookup behind the wait was cancelled, not just ignored.
        try await resolver.waitForCancelled(1)

        let retry = Task {
            await coordinator.begin(item: item(type: .movie), episode: nil, runtimeMinutes: 90, state: state,
                                    library: library, context: context)
        }
        try await resolver.waitForAsked(2)
        await resolver.release(.sources([source("a", "A 1080p")]))
        await retry.value
        #expect(coordinator.choices.map(\.id) == ["a"])
        #expect(await resolver.asked == 2, "one lookup per attempt")
        await settle(coordinator)
    }

    @Test("reconnecting re-runs a failed picker lookup once, after den-core's delay", .timeLimit(.minutes(1)))
    func pickerLookupRetriesOnceOnReconnection() async throws {
        let resolver = HeldCountingResolver()
        let clock = ManualSourceClock()
        let state = MobileAppState(secure: InMemorySecureStore(), playbackSources: resolver)
        await state.start()
        state.continueLocally()
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)
        let coordinator = MobileNativePlaybackCoordinator()
        coordinator.sourceWaitTimer = SourceWaitTimer(sleep: clock.sleep, jitter: { 0 })

        let open = Task {
            await coordinator.begin(item: item(type: .movie), episode: nil, runtimeMinutes: 90, state: state,
                                    library: library, context: context)
        }
        try await resolver.waitForAsked(1)
        await resolver.release(.unknown(SourcesNotice.unknown))
        await open.value
        coordinator.connectivityRestored()
        coordinator.connectivityRestored()
        try await clock.waitForSleepers()
        clock.advance(by: 0.499)
        #expect(await resolver.asked == 1)
        clock.advance(by: 0.001)
        try await resolver.waitForAsked(2)
        await resolver.release(.unknown(SourcesNotice.unknown))
        try await waitForPlaybackState(
            "the retried lookup to settle",
            observed: { "phase=\(coordinator.phase), sourceWait=\(String(describing: coordinator.sourceWait))" },
            until: { coordinator.phase != .resolving && coordinator.sourceWait == nil }
        )
        coordinator.connectivityRestored()
        for _ in 0..<200 { await Task.yield() }
        #expect(await resolver.asked == 2, "one automatic retry per lookup")
        coordinator.cancelChoosing()
        #expect(coordinator.sourceWait == nil)
        await settle(coordinator)
    }
}

/// Sleeps that return only when a test moves time past them.
private final class ManualSourceClock: @unchecked Sendable {
    private struct Sleeper { let deadline: Double; let continuation: CheckedContinuation<Void, any Error> }
    private let lock = NSLock()
    private var now = 0.0
    private var next = 0
    private var sleepers: [Int: Sleeper] = [:]
    private var cancelled: Set<Int> = []
    // Set while `lock` is held, so the published level follows the order of the sleeper changes.
    private let pending = MobileFixtureSignal("pending manual-clock sleepers")

    func waitForSleepers(_ count: Int = 1) async throws {
        try await pending.wait(atLeast: count)
    }

    @Sendable func sleep(_ duration: Duration) async throws {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        let id = lock.withLock { next += 1; return next }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let early = lock.withLock { () -> Bool in
                    if cancelled.remove(id) != nil { return true }
                    sleepers[id] = Sleeper(deadline: now + seconds, continuation: continuation)
                    pending.set(sleepers.count)
                    return false
                }
                if early { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let sleeper = lock.withLock { () -> Sleeper? in
                guard let sleeper = sleepers.removeValue(forKey: id) else { cancelled.insert(id); return nil }
                pending.set(sleepers.count)
                return sleeper
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by seconds: Double) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            now += seconds
            let ready = sleepers.filter { $0.value.deadline <= now }
            for id in ready.keys { sleepers[id] = nil }
            pending.set(sleepers.count)
            return ready.map(\.value.continuation)
        }
        for continuation in due { continuation.resume() }
    }
}

/// Holds every lookup until released, counts them, and answers a cancelled one at once.
private actor HeldCountingResolver: MobilePlaybackSourceResolving {
    private(set) var asked = 0
    private var held: [(id: UUID, continuation: CheckedContinuation<MobilePlaybackSourceResolution, Never>)] = []
    private nonisolated let askedEvents = MobileFixtureSignal("held lookups asked")
    private nonisolated let cancelledEvents = MobileFixtureSignal("held lookups cancelled")

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        let id = UUID()
        asked += 1
        askedEvents.increment()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in held.append((id, continuation)) }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    nonisolated func waitForAsked(_ count: Int) async throws {
        try await askedEvents.wait(atLeast: count)
    }

    nonisolated func waitForCancelled(_ count: Int) async throws {
        try await cancelledEvents.wait(atLeast: count)
    }

    private func cancel(_ id: UUID) {
        guard let index = held.firstIndex(where: { $0.id == id }) else { return }
        cancelledEvents.increment()
        held.remove(at: index).continuation.resume(returning: .failed("cancelled"))
    }

    func release(_ result: MobilePlaybackSourceResolution) {
        guard !held.isEmpty else { return }
        held.removeFirst().continuation.resume(returning: result)
    }
}

@MainActor
private final class MobileFreshAuthorityBox {
    var value: MobilePlaybackSourceAuthority = .unscoped
}

@MainActor
private struct MobileFreshCoordinatorRig {
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let coordinator: MobileNativePlaybackCoordinator
    let title: MediaItem
}

private struct MobileFreshIDSource: ExternalIDSource {
    func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs {
        ExternalIDs(imdb: IMDbID("tt0000042"))
    }
}

private actor MobileAiringHTTP: HTTPClient {
    static let a = URL(string: "https://mobile-atlas-a.example/manifest.json")!
    static let b = URL(string: "https://mobile-atlas-b.example/manifest.json")!

    private let holdA: Bool
    private var requests: [URLRequest] = []
    private var entered = false
    private nonisolated let held = MobileFixtureSignal("held airing requests")
    private var release: CheckedContinuation<Void, Never>?

    init(holdA: Bool = false) { self.holdA = holdA }

    func airingCount(host: String) -> Int {
        requests.count { $0.url?.host == host && $0.url?.path.contains("/airing/tv/") == true }
    }
    nonisolated func waitUntilHeld() async throws { try await held.wait() }
    func releaseHeld() { release?.resume(); release = nil }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let host = url.host ?? ""
        if url.path.hasSuffix("/manifest.json") {
            let id = host.contains("-a.") ? "org.den.atlas-a" : "org.den.atlas-b"
            return response(url, body: #"{"id":"\#(id)","name":"Atlas","version":"1","resources":["dataset"],"types":["series"]}"#)
        }
        if holdA, host == "mobile-atlas-a.example", url.path.contains("/airing/tv/"), !entered {
            entered = true
            held.increment()
            await withCheckedContinuation { release = $0 }
        }
        let service = host == "mobile-atlas-a.example" ? "A" : "B"
        let date = service == "A" ? "2026-10-30" : "2026-11-01"
        return response(
            url,
            body: #"{"source":"tvmaze","status":"running","service":"\#(service)","previous":{"season":2,"episode":1,"date":"\#(date)"},"upcoming":[]}"#,
            headers: ["Cache-Control": "public, max-age=777600"]
        )
    }

    private func response(_ url: URL, body: String, headers: [String: String] = [:])
        -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"].merging(headers) { $1 }
        )!)
    }
}

/// den-edge seen from home: no new routes table (the kept one stands) and every `/health` answers with JSON.
private struct HealthyRoutesProbe: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let healthy = request.url?.lastPathComponent == "health"
        let response = HTTPURLResponse(url: request.url!, statusCode: healthy ? 200 : 404, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (healthy ? Data(#"{"status":"ok"}"#.utf8) : Data(), response)
    }
}

private struct MobileValidManifestHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        return (Data(#"{"id":"org.den.mobile-test","resources":["stream"]}"#.utf8), response)
    }
}

private actor MobileHearthSelectionHTTP: HTTPClient {
    static let manifest = URL(string: "https://hearth.example/den/test-install/manifest.json")!

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let body: String
        if url.path.hasSuffix("/manifest.json") {
            body = #"{"id":"com.den.hearth","name":"Hearth","version":"1","resources":["stream"],"types":["movie"],"denInstallId":"install-opaque"}"#
        } else if url.path.contains("/stream/movie/") {
            let locale = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "denInterfaceLocale" })?.value ?? "en"
            body = #"""
            {"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"\#(locale)"},
             "streams":[
               {"name":"First","url":"https://media.example/first.mp4",
                "denSource":{"contentRef":"content-opaque","sourceOptionId":"source-first",
                             "readiness":"ready","actions":["play"]}},
               {"name":"Second","url":"https://media.example/second.mp4",
                "denSource":{"contentRef":"content-opaque","sourceOptionId":"source-second",
                             "readiness":"ready","actions":["play"]}}
             ]}
            """#
        } else {
            body = #"{"streams":[]}"#
        }
        return (
            Data(body.utf8),
            HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
        )
    }
}

private actor MobileFreshHTTP: HTTPClient {
    enum Reply: Sendable {
        case streams(String)
        case releases([String])
        case groupedReleases([(title: String, group: String)])
        case attributedReleases([AttributedRelease])
        case rich
        case empty
        case limited
        case failure
    }

    /// `attributes` is the body of the add-on's `attributes` object, e.g. `"resolution":"1080p"`.
    struct AttributedRelease: Sendable {
        let title: String
        let group: String
        let attributes: String
        var denSource: String?
    }

    struct Counts: Sendable, Equatable {
        let fresh: Int
        let plain: Int
        let early: Int
        let heldWarm: Int
        let heldFresh: Int
        let cancelledWarm: Int
    }

    struct WaitFailure: Error, Sendable, CustomStringConvertible {
        let expected: String
        let timeout: Duration
        let observed: Counts

        var description: String {
            "Timed out after \(timeout) waiting for \(expected); observed "
                + "fresh=\(observed.fresh), plain=\(observed.plain), heldWarm=\(observed.heldWarm), "
                + "heldFresh=\(observed.heldFresh), cancelledWarm=\(observed.cancelledWarm), "
                + "early=\(observed.early)"
        }
    }

    private enum WaitCondition: Sendable {
        case plainRequests(Int)
        case heldPlain
        case heldWarm(Int)
        case heldFresh(Int)
        case cancelledWarm(Int)

        var description: String {
            switch self {
            case .plainRequests(let count): "plain requests >= \(count)"
            case .heldPlain: "held plain request"
            case .heldWarm(let count): "held warm requests >= \(count)"
            case .heldFresh(let count): "held fresh requests >= \(count)"
            case .cancelledWarm(let count): "cancelled warm requests >= \(count)"
            }
        }
    }

    private struct Waiter {
        let condition: WaitCondition
        let continuation: CheckedContinuation<Void, any Error>
        let timeoutTask: Task<Void, Never>
    }

    /// A managed Hearth install (with `managedRoutes()`): `fresh`, the early-answer header and source presentation
    /// are Den extensions sent only to Den's own service. Without those routes it is an ordinary producer.
    static let manifest = URL(string: "https://hearth.example/den/fresh-install/manifest.json")!

    private var plainReplies: [Reply]
    private var freshReplies: [Reply]
    private var heldWarmCount: Int
    private var heldFreshCount: Int
    private let heldPlainRequest: Int?
    private let sourcePresentation: Bool
    private var freshRequests = 0
    private var plainRequests = 0
    private var earlyRequests = 0
    private var heldWarmEntered = 0
    private var heldFreshEntered = 0
    private var heldPlainEntered = false
    private var cancelledWarm = 0
    private var freshRelease: CheckedContinuation<Void, Never>?
    private var plainRelease: CheckedContinuation<Void, Never>?
    private var waiters: [UUID: Waiter] = [:]

    init(
        plain: [Reply], fresh: [Reply], heldWarmCount: Int = 0, heldFreshCount: Int = 0,
        heldPlainRequest: Int? = nil, sourcePresentation: Bool = false
    ) {
        plainReplies = plain
        freshReplies = fresh
        self.heldWarmCount = heldWarmCount
        self.heldFreshCount = heldFreshCount
        self.heldPlainRequest = heldPlainRequest
        self.sourcePresentation = sourcePresentation
    }

    // This actor records every request dimension before producing the deliberately varied fixture replies.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if url.path.hasSuffix("/manifest.json") {
            return response(url, body: #"{"id":"com.den.hearth","resources":["stream"],"denInstallId":"install-fresh"}"#)
        }
        guard url.path.contains("/stream/") else { throw URLError(.unsupportedURL) }
        if request.value(forHTTPHeaderField: AddonClient.earlyAnswerHeader) == "1" {
            earlyRequests += 1
        }
        let isFresh = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(where: { $0.name == "fresh" && $0.value == "1" }) == true
        let reply: Reply
        if isFresh {
            freshRequests += 1
            reply = freshReplies.isEmpty ? .failure : freshReplies.removeFirst()
            if heldFreshCount > 0 {
                heldFreshCount -= 1
                heldFreshEntered += 1
                resumeSatisfiedWaiters()
                await withCheckedContinuation { freshRelease = $0 }
            }
        } else {
            plainRequests += 1
            resumeSatisfiedWaiters()
            reply = plainReplies.isEmpty ? .empty : plainReplies.removeFirst()
            if plainRequests == heldPlainRequest {
                heldPlainEntered = true
                resumeSatisfiedWaiters()
                await withCheckedContinuation { plainRelease = $0 }
            }
            if request.cachePolicy == .reloadIgnoringLocalCacheData, heldWarmCount > 0 {
                heldWarmCount -= 1
                heldWarmEntered += 1
                resumeSatisfiedWaiters()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    cancelledWarm += 1
                    resumeSatisfiedWaiters()
                    throw error
                }
            }
        }
        switch reply {
        case .streams(let title):
            let escaped = title.replacingOccurrences(of: "\"", with: "\\\"")
            return response(
                url,
                body: "{\"streams\":[{\"title\":\"\(escaped)\",\"url\":\"https://media.example/title.mp4\"}]}"
            )
        case .releases(let titles):
            let streams = titles.enumerated().map { index, title in
                let escaped = title.replacingOccurrences(of: "\"", with: "\\\"")
                return "{\"title\":\"\(escaped)\",\"url\":\"https://media.example/title-\(index).mp4\"}"
            }.joined(separator: ",")
            return response(url, body: "{\"streams\":[\(streams)]}")
        case .groupedReleases(let releases):
            let streams = releases.enumerated().map { index, release in
                let title = release.title.replacingOccurrences(of: "\"", with: "\\\"")
                let group = release.group.replacingOccurrences(of: "\"", with: "\\\"")
                return "{\"title\":\"\(title)\",\"url\":\"https://media.example/group-\(index).mp4\"," +
                    "\"behaviorHints\":{\"bingeGroup\":\"\(group)\"}}"
            }.joined(separator: ",")
            return response(url, body: "{\"streams\":[\(streams)]}")
        case .attributedReleases(let releases):
            let streams = releases.enumerated().map { index, release in
                let control = release.denSource.map { ",\"denSource\":{\($0)}" } ?? ""
                return "{\"title\":\"\(release.title)\",\"url\":\"https://media.example/quality-\(index).mp4\"," +
                    "\"behaviorHints\":{\"bingeGroup\":\"\(release.group)\"}," +
                    "\"attributes\":{\(release.attributes)}\(control)}"
            }.joined(separator: ",")
            let requestedLocale = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "denInterfaceLocale" })?.value ?? "en"
            let envelope = sourcePresentation
                ? "\"denSourcePresentation\":{\"version\":1,\"minimumClientVersion\":1," +
                    "\"interfaceLocale\":\"\(requestedLocale)\"},"
                : ""
            return response(url, body: "{\(envelope)\"streams\":[\(streams)]}")
        case .rich:
            return response(
                url,
                body: #"""
                {"streams":[{
                  "title":"https://user:secret@addon.example/install/token",
                  "url":"https://media.example/title.mp4",
                  "attributes":{"resolution":"2160p","source":"WEB-DL","codec":"hevc","hdr":true,
                    "hdrFormat":"HDR10+","audioCodec":"truehd","audioChannels":"7.1","atmos":true,
                    "sizeBytes":1136580921,"packSizeBytes":68000000000,"cached":false}
                }]}
                """#
            )
        case .empty:
            return response(url, body: #"{"streams":[]}"#)
        case .limited:
            return response(
                url, body: #"{"streams":[{"title":"held","url":"https://media.example/held.mp4"}]}"#,
                headers: ["X-Den-Fresh": "limited"]
            )
        case .failure:
            throw URLError(.cannotConnectToHost)
        }
    }

    func waitForHeldWarm(timeout: Duration = .seconds(5)) async throws {
        try await wait(for: .heldWarm(1), timeout: timeout)
    }

    func waitForHeldFresh(timeout: Duration = .seconds(5)) async throws {
        try await wait(for: .heldFresh(1), timeout: timeout)
    }

    func waitForHeldPlain(timeout: Duration = .seconds(5)) async throws {
        try await wait(for: .heldPlain, timeout: timeout)
    }

    func releaseHeldPlain() {
        plainRelease?.resume()
        plainRelease = nil
    }

    func releaseHeldFresh() {
        freshRelease?.resume()
        freshRelease = nil
    }

    func waitForCancelledWarm(timeout: Duration = .seconds(5)) async throws {
        try await wait(for: .cancelledWarm(1), timeout: timeout)
    }

    func waitForPlainRequests(
        _ count: Int, timeout: Duration = .seconds(5), onWait: (@Sendable () -> Void)? = nil
    ) async throws {
        try await wait(for: .plainRequests(count), timeout: timeout, onWait: onWait)
    }

    func counts() -> Counts {
        Counts(fresh: freshRequests, plain: plainRequests, early: earlyRequests,
               heldWarm: heldWarmEntered, heldFresh: heldFreshEntered, cancelledWarm: cancelledWarm)
    }

    func pendingWaiterCount() -> Int { waiters.count }

    private func wait(
        for condition: WaitCondition, timeout: Duration, onWait: (@Sendable () -> Void)? = nil
    ) async throws {
        guard !isSatisfied(condition) else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                guard !isSatisfied(condition) else {
                    continuation.resume()
                    return
                }
                let timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    await self?.timeoutWaiter(id, after: timeout)
                }
                waiters[id] = Waiter(
                    condition: condition, continuation: continuation, timeoutTask: timeoutTask
                )
                onWait?()
                if Task.isCancelled { cancelWaiter(id) }
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelWaiter(id) }
        }
    }

    private func isSatisfied(_ condition: WaitCondition) -> Bool {
        switch condition {
        case .plainRequests(let count): plainRequests >= count
        case .heldPlain: heldPlainEntered
        case .heldWarm(let count): heldWarmEntered >= count
        case .heldFresh(let count): heldFreshEntered >= count
        case .cancelledWarm(let count): cancelledWarm >= count
        }
    }

    private func resumeSatisfiedWaiters() {
        let satisfied = waiters.compactMap { id, waiter in
            isSatisfied(waiter.condition) ? id : nil
        }
        for id in satisfied {
            guard let waiter = waiters.removeValue(forKey: id) else { continue }
            waiter.timeoutTask.cancel()
            waiter.continuation.resume()
        }
    }

    private func timeoutWaiter(_ id: UUID, after timeout: Duration) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: WaitFailure(
            expected: waiter.condition.description, timeout: timeout, observed: counts()
        ))
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func response(_ url: URL, body: String, headers: [String: String] = [:])
        -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"].merging(headers) { _, new in new }
        )!
        return (Data(body.utf8), response)
    }
}

@MainActor
private final class HandoffPlaybackBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    private(set) var state = MobilePlaybackState.idle {
        didSet { publishLevels() }
    }
    private var continuation: AsyncStream<MobilePlaybackProgress>.Continuation? {
        didSet { publishLevels() }
    }
    private let playingWithSubscriber = MobileFixtureSignal("backend playing with a progress subscriber")
    private let idle = MobileFixtureSignal("backend idle", value: 1)
    private let initialProgress: MobilePlaybackProgress
    private(set) var audioTracks: [MediaTrack] = []
    private(set) var subtitleTracks: [MediaTrack] = []
    private var trackContinuation: AsyncStream<PlayerTrackInventory>.Continuation?
    private(set) var selectedAudioTrackID: Int?
    private(set) var selectedSubtitleTrackID: Int?
    private(set) var loadedStartAt: TimeInterval?
    private(set) var loadCount = 0
    private(set) var loadedURLs: [URL] = []
    private var loadResults: [Bool]
    private var hangingLoads: Int
    private var hungLoad: CheckedContinuation<Bool, Never>?
    var stopReleasesHungLoad = true
    private(set) var playCount = 0
    private(set) var stopCount = 0
    let reportedFailure: PlaybackFailure?
    var failure: PlaybackFailure? { reportedFailure }

    init(initialProgress: MobilePlaybackProgress = .init(time: 1_200, duration: 2_400),
         loadResults: [Bool] = [], hangingLoads: Int = 0, reportedFailure: PlaybackFailure? = nil) {
        self.hangingLoads = hangingLoads
        self.initialProgress = initialProgress
        self.loadResults = loadResults
        self.reportedFailure = reportedFailure
    }

    func progress() -> AsyncStream<MobilePlaybackProgress> {
        AsyncStream { continuation in
            self.continuation = continuation
            continuation.yield(initialProgress)
        }
    }

    func trackInventories() -> AsyncStream<PlayerTrackInventory> {
        AsyncStream { continuation in
            self.trackContinuation = continuation
            continuation.yield(.init(audio: self.audioTracks, subtitles: self.subtitleTracks))
        }
    }

    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        state = .loading
        loadCount += 1
        loadedURLs.append(url)
        loadedStartAt = startAt
        if hangingLoads > 0 {
            // An engine whose open never answers (a ticket stuck on 503); only `stop()` ends it, as the real one.
            hangingLoads -= 1
            return await withCheckedContinuation { hungLoad = $0 }
        }
        return loadResults.isEmpty ? true : loadResults.removeFirst()
    }

    func play() {
        playCount += 1
        state = .playing
    }
    func pause() { if state != .idle { state = .paused } }

    /// Answers the hung open late, as a 503-ing ticket that finally redirects does.
    func releaseHungLoad(returning result: Bool) {
        hungLoad?.resume(returning: result)
        hungLoad = nil
    }

    func stop() {
        stopCount += 1
        if stopReleasesHungLoad { releaseHungLoad(returning: false) }
        state = .idle
        continuation?.finish()
        continuation = nil
    }
    func seek(to time: TimeInterval) async {}
    func selectTrack(_ track: MediaTrack) {
        switch track.kind {
        case .audio: selectedAudioTrackID = track.id
        case .subtitle: selectedSubtitleTrackID = track.id
        }
    }
    func clearSubtitle() { selectedSubtitleTrackID = nil }
    /// In-place reloads the stall ladder asked for.
    private(set) var resyncCount = 0
    func resync() async -> PlayerResyncOutcome {
        resyncCount += 1
        return .succeeded
    }

    func publishTracks(audio: [MediaTrack], subtitles: [MediaTrack]) {
        audioTracks = audio
        subtitleTracks = subtitles
        trackContinuation?.yield(.init(audio: audio, subtitles: subtitles))
    }

    func fail(_ message: String) { state = .failed(message) }

    func finishNaturally(publishesProgress: Bool = true) {
        if publishesProgress { continuation?.yield(.init(time: 2_400, duration: 2_400)) }
        state = .ended
    }

    func advance(to time: TimeInterval, duration: TimeInterval) {
        continuation?.yield(.init(time: time, duration: duration))
    }

    func waitUntilPlaying() async throws {
        try await playingWithSubscriber.wait()
    }

    func waitUntilIdle() async throws {
        try await idle.wait()
    }

    private func publishLevels() {
        playingWithSubscriber.set(state == .playing && continuation != nil ? 1 : 0)
        idle.set(state == .idle ? 1 : 0)
    }
}

@MainActor
private final class HandoffBackendFactory {
    private(set) var values: [HandoffPlaybackBackend] = []
    private let initialProgress: MobilePlaybackProgress
    private let created = MobileFixtureSignal("created playback backends")

    init(initialProgress: MobilePlaybackProgress = .init(time: 1_200, duration: 2_400)) {
        self.initialProgress = initialProgress
    }

    func make() -> MobilePlaybackBackend {
        let seam = HandoffPlaybackBackend(initialProgress: initialProgress)
        values.append(seam)
        created.increment()
        return MobilePlaybackBackend(implementation: seam, replacementFactory: { _ in seam })
    }

    func waitForCount(_ count: Int) async throws {
        try await created.wait(atLeast: count)
    }
}

private extension MobileNativePlayerSession {
    var waitDescription: String {
        "phase=\(phase), time=\(progress.time), duration=\(progress.duration), "
            + "persistedViewing=\(persistedViewing), finalReceiptFailure=\(finalReceiptFailure != nil), "
            + "showsStillWatching=\(showsStillWatching)"
    }

    func waitUntilRetiredAfterCompletion() async throws {
        try await waitForPhase(.retired)
    }

    func waitUntilStillWatching() async throws {
        try await waitForPlaybackState(
            "the Still Watching prompt", observed: { waitDescription }, until: { showsStillWatching }
        )
    }

    func waitForPhase(_ expected: Phase) async throws {
        try await waitForPlaybackState(
            "player phase \(expected)", observed: { waitDescription }, until: { phase == expected }
        )
    }

    func waitWhilePreparing() async throws {
        try await waitForPlaybackState(
            "player preparation to finish", observed: { waitDescription }, until: { phase != .preparing }
        )
    }

    func waitForProgressTime(_ time: TimeInterval) async throws {
        try await waitForPlaybackState(
            "player progress time \(time)", observed: { waitDescription }, until: { progress.time == time }
        )
    }

    func waitForPersistedViewing(_ expected: PlaybackViewing) async throws {
        try await waitForPlaybackState(
            "persisted viewing \(expected)", observed: { waitDescription },
            until: { persistedViewing == expected }
        )
    }

    func waitForFinalReceiptFailure() async throws {
        try await waitForPlaybackState(
            "a visible final receipt failure", observed: { waitDescription },
            until: { finalReceiptFailure != nil }
        )
    }

    func waitForTrackCounts(audio: Int, subtitles: Int) async throws {
        try await waitForPlaybackState(
            "\(audio) audio and \(subtitles) subtitle tracks",
            observed: { "audio=\(audioTracks.count), subtitles=\(subtitleTracks.count)" },
            until: { audioTracks.count == audio && subtitleTracks.count == subtitles }
        )
    }
}

private extension MobileNativePlaybackCoordinator {
    func waitForPlayerProgressTime(_ time: TimeInterval) async throws {
        try await waitForPlaybackState(
            "current player progress time \(time)",
            observed: { "player=\(player?.waitDescription ?? "nil")" },
            until: { player?.progress.time == time }
        )
    }

    func waitForDismissedReceiptFailure(visible: Bool) async throws {
        try await waitForPlaybackState(
            visible ? "a dismissed receipt failure" : "the dismissed receipt failure to clear",
            observed: { "dismissedFinalReceiptFailure=\(dismissedFinalReceiptFailure != nil), phase=\(phase)" },
            until: { (dismissedFinalReceiptFailure != nil) == visible }
        )
    }
}

private actor NextEpisodeSkipWarmRecorder {
    private var episodes: [EpisodeCoord] = []
    private nonisolated let warmed = MobileFixtureSignal("next-episode skip warms")

    func warm(
        _ state: MobileAppState, _ item: MediaItem, _ episode: EpisodeCoord, _ duration: TimeInterval?
    ) async -> SkipSegments {
        _ = state
        _ = item
        _ = duration
        episodes.append(episode)
        warmed.increment()
        return .none
    }

    func values() -> [EpisodeCoord] { episodes }

    nonisolated func waitForCount(_ count: Int, timeout: Duration = .seconds(5)) async throws {
        try await warmed.wait(atLeast: count, timeout: timeout)
    }
}

/// A cancellation-insensitive SkipDB fixture: retiring the client task cannot complete the call, so the production
/// post-await authority fence has to reject the late answer rather than relying on cooperative cancellation.
private actor HeldNextEpisodeSkipWarm {
    private nonisolated let entered = MobileFixtureSignal("held next-episode SkipDB warm")
    private var release: CheckedContinuation<SkipSegments, Never>?

    func warm(
        _ state: MobileAppState, _ item: MediaItem, _ episode: EpisodeCoord, _ duration: TimeInterval?
    ) async -> SkipSegments {
        _ = state
        _ = item
        _ = episode
        _ = duration
        entered.increment()
        return await withCheckedContinuation { release = $0 }
    }

    nonisolated func waitUntilHeld() async throws { try await entered.wait() }
    func releaseHeld(_ segments: SkipSegments = .none) {
        release?.resume(returning: segments)
        release = nil
    }
}

/// SkipDB answering empty until a scan "finishes", then with the detected segments.
private final class LateScanSkipReads: @unchecked Sendable {
    private let lock = NSLock()
    private let detected: SkipSegments
    private let afterReads: Int
    private var reads = 0

    init(detected: SkipSegments, afterReads: Int) {
        self.detected = detected
        self.afterReads = afterReads
    }

    var count: Int { lock.withLock { reads } }

    func next() async -> SkipSegments {
        lock.withLock {
            reads += 1
            return reads >= afterReads ? detected : .none
        }
    }
}

private actor PrefetchGroupRecorder {
    private var groups: [String?] = []
    private nonisolated let appended = MobileFixtureSignal("prefetch window groups")
    func append(_ group: String?) {
        groups.append(group)
        appended.increment()
    }
    func values() -> [String?] { groups }
    nonisolated func waitForCount(_ count: Int, timeout: Duration = .seconds(5)) async throws {
        try await appended.wait(atLeast: count, timeout: timeout)
    }
}

private actor HandoffResolver: MobilePlaybackSourceResolving {
    struct WaitFailure: Error, CustomStringConvertible {
        let expectedCount: Int
        let timeout: Duration
        let resolvedEpisodes: [Int?]
        let preparedEpisodes: [Int?]

        var description: String {
            "expected at least \(expectedCount) handoff resolves within \(timeout); "
                + "resolvedEpisodes=\(resolvedEpisodes), preparedEpisodes=\(preparedEpisodes)"
        }
    }

    private struct ResolutionWaiter {
        let expectedCount: Int
        let continuation: CheckedContinuation<Void, any Error>
        let timeoutTask: Task<Void, Never>
    }

    nonisolated let choice: MobilePlaybackSource
    nonisolated let bingeGroup: String?
    private let heldEpisode: Int?
    private let heldPreparationEpisode: Int?
    private let oneShotEpisode: Int?
    private let oneShotResolution: MobilePlaybackSourceResolution?
    private var deliveredOneShot = false
    private var resolutions: [Int?] = []
    private var preparations: [Int?] = []
    private var resolutionWaiters: [UUID: ResolutionWaiter] = [:]
    private var held: [CheckedContinuation<MobilePlaybackSourceResolution, Never>] = []
    private nonisolated let heldReleases = MobileFixtureSignal("held resolution releases")
    private var heldPreparation: CheckedContinuation<MobilePlaybackPlanResolution, Never>?
    private nonisolated let preparationsHeld = MobileFixtureSignal("held preparations")
    private nonisolated let heldPreparationReleases = MobileFixtureSignal("held preparation releases")

    init(
        choice: MobilePlaybackSource, heldEpisode: Int? = nil, heldPreparationEpisode: Int? = nil,
        oneShotEpisode: Int? = nil, oneShotResolution: MobilePlaybackSourceResolution? = nil,
        bingeGroup: String? = nil
    ) {
        self.choice = choice
        self.bingeGroup = bingeGroup
        self.heldEpisode = heldEpisode
        self.heldPreparationEpisode = heldPreparationEpisode
        self.oneShotEpisode = oneShotEpisode
        self.oneShotResolution = oneShotResolution
    }

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        resolutions.append(request.episode)
        resumeSatisfiedResolutionWaiters()
        if let oneShotEpisode, request.episode == oneShotEpisode,
           let oneShotResolution, !deliveredOneShot {
            deliveredOneShot = true
            return oneShotResolution
        }
        if let heldEpisode, request.episode == heldEpisode {
            return await withCheckedContinuation { held.append($0) }
        }
        return .sources([choice])
    }

    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution {
        preparations.append(request.episode)
        if let heldPreparationEpisode, request.episode == heldPreparationEpisode {
            return await withCheckedContinuation {
                heldPreparation = $0
                preparationsHeld.increment()
            }
        }
        return plan(for: request.episode)
    }

    private func plan(for episode: Int?) -> MobilePlaybackPlanResolution {
        let suffix = episode.map(String.init) ?? "movie"
        let candidate = StreamCandidate(
            id: "\(choice.id)-\(suffix)", origin: .addon,
            url: URL(string: "https://media.example/\(suffix).mp4")!,
            title: choice.label, container: .mp4
        )
        return .plan(MobilePlaybackPlan(
            choice: choice, candidates: [.init(stream: candidate, bingeGroup: bingeGroup)]
        ))
    }

    func waitForResolveCount(_ count: Int, timeout: Duration = .seconds(5)) async throws {
        guard resolutions.count < count else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                guard resolutions.count < count else {
                    continuation.resume()
                    return
                }
                let timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    await self?.timeoutResolutionWaiter(id, after: timeout)
                }
                resolutionWaiters[id] = ResolutionWaiter(
                    expectedCount: count, continuation: continuation, timeoutTask: timeoutTask
                )
                if Task.isCancelled { cancelResolutionWaiter(id) }
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelResolutionWaiter(id) }
        }
    }

    func pendingResolutionWaiterCount() -> Int { resolutionWaiters.count }

    private func resumeSatisfiedResolutionWaiters() {
        let satisfied = resolutionWaiters.compactMap { id, waiter in
            resolutions.count >= waiter.expectedCount ? id : nil
        }
        for id in satisfied {
            guard let waiter = resolutionWaiters.removeValue(forKey: id) else { continue }
            waiter.timeoutTask.cancel()
            waiter.continuation.resume()
        }
    }

    private func timeoutResolutionWaiter(_ id: UUID, after timeout: Duration) {
        guard let waiter = resolutionWaiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: WaitFailure(
            expectedCount: waiter.expectedCount, timeout: timeout,
            resolvedEpisodes: resolutions, preparedEpisodes: preparations
        ))
    }

    private func cancelResolutionWaiter(_ id: UUID) {
        guard let waiter = resolutionWaiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(throwing: CancellationError())
    }

    func releaseHeld() {
        let waiting = held
        held.removeAll()
        for continuation in waiting { continuation.resume(returning: .sources([choice])) }
        heldReleases.increment()
    }

    nonisolated func waitUntilHeldReleased() async throws {
        try await heldReleases.wait()
    }

    nonisolated func waitUntilPreparationHeld() async throws {
        try await preparationsHeld.wait()
    }

    func releaseHeldPreparation() {
        heldPreparation?.resume(returning: plan(for: heldPreparationEpisode))
        heldPreparation = nil
        heldPreparationReleases.increment()
    }

    nonisolated func waitUntilHeldPreparationReleased() async throws {
        try await heldPreparationReleases.wait()
    }

    func resolveEpisodes() -> [Int?] { resolutions }
    func prepareEpisodes() -> [Int?] { preparations }
}

private actor SubtitleHTTPClient: HTTPClient {
    let body: Data
    init(body: Data) { self.body = body }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/x-subrip"]
        ) else { throw URLError(.badURL) }
        return (body, response)
    }
}

private actor ControlledResolver: MobilePlaybackSourceResolving {
    private var continuation: CheckedContinuation<MobilePlaybackSourceResolution, Never>?
    private nonisolated let requested = MobileFixtureSignal("held resolve requests")

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        requested.increment()
        return await withCheckedContinuation { continuation = $0 }
    }

    nonisolated func waitUntilRequested() async throws {
        try await requested.wait()
    }

    func release(_ result: MobilePlaybackSourceResolution) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private struct ImmediateResolver: MobilePlaybackSourceResolving {
    let result: MobilePlaybackSourceResolution
    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution { result }
}

private actor SequenceResolver: MobilePlaybackSourceResolving {
    private var results: [MobilePlaybackSourceResolution]
    private var seen: [MobilePlaybackSourceRequest] = []

    init(_ results: [MobilePlaybackSourceResolution]) { self.results = results }

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        seen.append(request)
        return results.isEmpty ? .failed("No fixture result.") : results.removeFirst()
    }

    func requests() -> [MobilePlaybackSourceRequest] { seen }
}

private actor ControlledPreparationResolver: MobilePlaybackSourceResolving {
    let choice: MobilePlaybackSource
    private var continuation: CheckedContinuation<MobilePlaybackPlanResolution, Never>?
    private nonisolated let preparing = MobileFixtureSignal("held preparations")

    init(choice: MobilePlaybackSource) { self.choice = choice }

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        .sources([choice])
    }

    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution {
        preparing.increment()
        return await withCheckedContinuation { continuation = $0 }
    }

    nonisolated func waitUntilPreparing() async throws {
        try await preparing.wait()
    }

    func releasePlan(for item: MediaItem) {
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.example/title.mp4")!,
            title: choice.label, container: .mp4
        )
        continuation?.resume(returning: .plan(MobilePlaybackPlan(choice: choice, candidate: candidate)))
        continuation = nil
    }
}

private actor SwitchingResolver: MobilePlaybackSourceResolving {
    let choice: MobilePlaybackSource
    private var resolveCount = 0
    private var prepareCount = 0
    private nonisolated let replacementPreparations = MobileFixtureSignal("held replacement preparations")
    private var replacementContinuation: CheckedContinuation<MobilePlaybackPlanResolution, Never>?

    init(choice: MobilePlaybackSource) { self.choice = choice }

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        resolveCount += 1
        return .sources([choice])
    }

    @MainActor func canPrepareCachedChoices(for request: MobilePlaybackSourceRequest) -> Bool { true }

    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async -> MobilePlaybackPlanResolution {
        prepareCount += 1
        if prepareCount > 1 {
            replacementPreparations.increment()
            return await withCheckedContinuation { replacementContinuation = $0 }
        }
        return plan()
    }

    func resolveCallCount() -> Int { resolveCount }

    nonisolated func waitForReplacementPreparations(_ count: Int) async throws {
        try await replacementPreparations.wait(atLeast: count)
    }

    func releaseReplacementPlan() {
        replacementContinuation?.resume(returning: plan())
        replacementContinuation = nil
    }

    private func plan() -> MobilePlaybackPlanResolution {
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.example/title.mp4")!,
            title: choice.label, container: .mp4
        )
        return .plan(MobilePlaybackPlan(choice: choice, candidate: candidate))
    }
}

private actor ActiveRefreshResolver: MobilePlaybackSourceResolving {
    let choice: MobilePlaybackSource
    let caveat: StreamListCaveat
    private var choicesByID: [String: MobilePlaybackSource]
    private var seen: [MobilePlaybackSourceRequest] = []
    private var prepared: [MobilePlaybackSourceRequest] = []
    private nonisolated let freshRequests = MobileFixtureSignal("held fresh requests")
    private var freshContinuation: CheckedContinuation<MobilePlaybackSourceResolution, Never>?

    init(choice: MobilePlaybackSource, caveat: StreamListCaveat) {
        self.choice = choice
        self.caveat = caveat
        choicesByID = [choice.id: choice]
    }

    func resolve(_ request: MobilePlaybackSourceRequest) async -> MobilePlaybackSourceResolution {
        seen.append(request)
        guard request.fresh else { return .sources([choice], caveat: caveat) }
        freshRequests.increment()
        return await withCheckedContinuation { freshContinuation = $0 }
    }

    @MainActor func canPrepareCachedChoices(for request: MobilePlaybackSourceRequest) -> Bool { true }

    func prepare(choiceID: String, for request: MobilePlaybackSourceRequest) async
        -> MobilePlaybackPlanResolution {
        prepared.append(request)
        guard let selected = choicesByID[choiceID] else { return .unavailable("That release changed.") }
        let candidate = StreamCandidate(
            id: selected.id, origin: .addon,
            url: URL(string: "https://media.example/\(selected.id).mp4")!,
            title: selected.label, container: .mp4
        )
        return .plan(MobilePlaybackPlan(choice: selected, candidate: candidate))
    }

    nonisolated func waitForFreshRequests(_ count: Int) async throws {
        try await freshRequests.wait(atLeast: count)
    }

    func releaseFresh(_ result: MobilePlaybackSourceResolution) {
        if case .sources(let sources, _) = result {
            for source in sources { choicesByID[source.id] = source }
        }
        freshContinuation?.resume(returning: result)
        freshContinuation = nil
    }

    func requests() -> [MobilePlaybackSourceRequest] { seen }
    func preparedRequests() -> [MobilePlaybackSourceRequest] { prepared }
}

@MainActor
@Suite("Mobile paused progress cadence")
struct MobilePausedProgressCadenceTests {
    private final class LockedClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = ContinuousClock.now

        func now() -> ContinuousClock.Instant {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(by duration: Duration) {
            lock.lock()
            current = current.advanced(by: duration)
            lock.unlock()
        }
    }

    @MainActor
    private final class Harness {
        let title: MediaItem
        let library: LibraryModel
        let backend: HandoffPlaybackBackend
        let cadenceGate: MobileFinalReceiptGate
        let finalGate: MobileFinalReceiptGate
        let clock = LockedClock()
        let player: MobileNativePlayerSession

        init() throws {
            let title = MediaItem(
                identifier: MediaIdentifier(550, .movie), title: "Paused Test", overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
            )
            let state = MobileAppState(
                secure: InMemorySecureStore(),
                testingLibrarySeed: [LibraryRecord(
                    id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
                )]
            )
            let library = try #require(state.library)
            let backend = HandoffPlaybackBackend(initialProgress: .init(time: 0, duration: 2_400))
            let cadenceGate = MobileFinalReceiptGate()
            let finalGate = MobileFinalReceiptGate()
            let choice = MobilePlaybackSource(id: "release", label: "1080p")
            let candidate = StreamCandidate(
                id: choice.id, origin: .addon, url: URL(string: "https://media.example/movie.mp4")!,
                title: choice.label, container: .mp4
            )
            let clock = self.clock
            self.title = title
            self.library = library
            self.backend = backend
            self.cadenceGate = cadenceGate
            self.finalGate = finalGate
            self.player = MobileNativePlayerSession(
                plan: MobilePlaybackPlan(choice: choice, candidate: candidate),
                item: title, episode: nil, startAt: 0, state: state, library: library,
                context: MobileContentContext(state: state, library: library),
                session: nil, metadataAuthorityRevision: nil, preferences: PairedPlaybackPreferences(),
                backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
                persistFinalReceipt: finalGate.persist, persistProgressReceipt: cadenceGate.persist,
                now: { clock.now() }
            )
        }
    }

    @Test("long paused playback does not re-save on the 30s cadence, then resumes and finishes cleanly",
          .timeLimit(.minutes(1)))
    func pausedAetherTicksDoNotPersistOnCadence() async throws {
        let harness = try Harness()
        try await harness.backend.waitUntilPlaying()
        harness.backend.advance(to: 600, duration: 2_400)
        try await harness.cadenceGate.waitForCompletions(1)
        let playingSaved = try #require(await harness.library.durableRecord(harness.title.identifier))
        #expect(playingSaved.timeSeconds == 600 && playingSaved.playing == true)

        // Pausing commits one explicit paused receipt immediately.
        harness.player.togglePlayback()
        #expect(harness.player.phase == .paused)
        try await harness.cadenceGate.waitForCompletions(2)
        let pausedSaved = try #require(await harness.library.durableRecord(harness.title.identifier))
        #expect(pausedSaved.timeSeconds == 600 && pausedSaved.playing == false)

        // Simulate a long paused Aether interval: clock passes multiple 30s cadences while ticks keep arriving.
        for _ in 0..<4 {
            harness.clock.advance(by: .seconds(35))
            harness.backend.advance(to: 600, duration: 2_400)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.cadenceGate.count() == 2, "paused ticks must not trigger periodic progress saves")
        #expect(await harness.library.durableRecord(harness.title.identifier)?.progress.at == pausedSaved.progress.at)

        // Resuming and moving forward writes once when the cadence is due, and finish writes the final receipt once.
        harness.player.togglePlayback()
        #expect(harness.player.phase == .playing)
        harness.backend.advance(to: 900, duration: 2_400)
        try await harness.cadenceGate.waitForCompletions(3)
        let resumedSaved = try #require(await harness.library.durableRecord(harness.title.identifier))
        #expect(resumedSaved.timeSeconds == 900 && resumedSaved.playing == true)

        #expect(await harness.player.finish())
        #expect(harness.finalGate.count() == 1)
        let finalSaved = try #require(await harness.library.durableRecord(harness.title.identifier))
        #expect(finalSaved.timeSeconds == 900 && finalSaved.playing == false)
    }
}
