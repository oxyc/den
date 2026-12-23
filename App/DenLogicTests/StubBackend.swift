import DenKit
import Foundation
@testable import Den

/// A scriptable backend so PlayerModel's fallback orchestration can be tested headlessly
/// (the player is the riskiest subsystem). `loadResults` is consumed one per `load` call.
///
/// `PlayerBackend` is nonisolated, so its async requirements (`load`, `seek`, `resync`,
/// `reopenAfterBackground`) run on the cooperative pool while the test and PlayerModel use the stub on the
/// main actor, and a stall ladder starts several `resync`s at once. Every field therefore lives in `stored`
/// and is read and written only under `lock`: two unguarded `calls.append`s on different threads corrupt the
/// array's buffer and crash the test process.
final class StubBackend: PlayerBackend, @unchecked Sendable {
    private struct Stored {
        var loadResults: [Bool] = []
        var hangingLoads = 0
        var hungLoad: CheckedContinuation<Bool, Never>?
        /// A release that arrived between the hung `load` recording itself and parking its continuation.
        var earlyHungAnswer: Bool?
        var calls: [String] = []
        var loadedURLs: [URL] = []
        var loadedHeaders: [[String: String]?] = []
        var reportedState: PlaybackState = .idle
        var reportedStall: PlaybackStall?
        var reportedTelemetry: PlaybackTelemetry?
        var reportedFirstFrame: Bool?
        var reportedFailure: PlaybackFailure?
        var reportedSwitchingDecoder = false
        var reopenOutcome: PlaybackReopenOutcome = .reopened
        var resyncOperation: (@Sendable () async -> PlayerResyncOutcome)?
        var writesCriteriaOnLoad = false
        var criteriaDecidedAt: ContinuousClock.Instant?
    }

    let kind: EngineKind
    private let lock = NSLock()
    private var stored = Stored()
    init(kind: EngineKind) { self.kind = kind }

    private func locked<T>(_ body: (inout Stored) -> T) -> T { lock.withLock { body(&stored) } }

    var loadResults: [Bool] {
        get { locked { $0.loadResults } }
        set { locked { $0.loadResults = newValue } }
    }
    /// How many of the next `load` calls never answer until `releaseHungLoad` — an engine whose open is stuck.
    var hangingLoads: Int {
        get { locked { $0.hangingLoads } }
        set { locked { $0.hangingLoads = newValue } }
    }
    var calls: [String] { locked { $0.calls } }
    var loadedURLs: [URL] { locked { $0.loadedURLs } }
    var loadedHeaders: [[String: String]?] { locked { $0.loadedHeaders } }

    var reportedState: PlaybackState {
        get { locked { $0.reportedState } }
        set { locked { $0.reportedState = newValue } }
    }
    var state: PlaybackState { reportedState }
    func progress() -> AsyncStream<PlaybackProgress> { AsyncStream { _ in } }
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        let hangs = locked { stored in
            stored.calls.append("load"); stored.loadedURLs.append(url); stored.loadedHeaders.append(headers)
            if stored.writesCriteriaOnLoad { stored.criteriaDecidedAt = .now }
            guard stored.hangingLoads > 0 else { return false }
            stored.hangingLoads -= 1
            return true
        }
        if hangs {
            return await withCheckedContinuation { continuation in
                let early = locked { stored -> Bool? in
                    defer { stored.earlyHungAnswer = nil }
                    if stored.earlyHungAnswer == nil { stored.hungLoad = continuation }
                    return stored.earlyHungAnswer
                }
                if let early { continuation.resume(returning: early) }
            }
        }
        return locked { $0.loadResults.isEmpty ? true : $0.loadResults.removeFirst() }
    }
    /// Answers the hung open late, as a ticket that finally redirects does.
    func releaseHungLoad(returning result: Bool) {
        let hungLoad = locked { stored in
            defer { stored.hungLoad = nil }
            if stored.hungLoad == nil { stored.earlyHungAnswer = result }
            return stored.hungLoad
        }
        hungLoad?.resume(returning: result)
    }
    func play() { locked { $0.calls.append("play") } }
    func pause() { locked { $0.calls.append("pause") } }
    /// Like `AetherBackend`, a stop retires the load's decoder switch (`DecoderSwitchPresentation`).
    func stop() { locked { $0.calls.append("stop"); $0.reportedSwitchingDecoder = false } }
    func seek(to time: TimeInterval) async {}
    var audioTracks: [MediaTrack] { [] }
    var subtitleTracks: [MediaTrack] { [] }
    func selectTrack(_ track: MediaTrack) {}

    // What the engine reports about itself — the inputs the stall ladder judges, scriptable so the
    // wrong-signal bugs (an unknown rate read as a dead pipe, a seek read as a freeze) are assertable.
    var reportedStall: PlaybackStall? {
        get { locked { $0.reportedStall } }
        set { locked { $0.reportedStall = newValue } }
    }
    var reportedTelemetry: PlaybackTelemetry? {
        get { locked { $0.reportedTelemetry } }
        set { locked { $0.reportedTelemetry = newValue } }
    }
    var reportedFirstFrame: Bool? {
        get { locked { $0.reportedFirstFrame } }
        set { locked { $0.reportedFirstFrame = newValue } }
    }
    var reportedFailure: PlaybackFailure? {
        get { locked { $0.reportedFailure } }
        set { locked { $0.reportedFailure = newValue } }
    }
    var reportedSwitchingDecoder: Bool {
        get { locked { $0.reportedSwitchingDecoder } }
        set { locked { $0.reportedSwitchingDecoder = newValue } }
    }
    var reopenOutcome: PlaybackReopenOutcome {
        get { locked { $0.reopenOutcome } }
        set { locked { $0.reopenOutcome = newValue } }
    }
    var resyncOperation: (@Sendable () async -> PlayerResyncOutcome)? {
        get { locked { $0.resyncOperation } }
        set { locked { $0.resyncOperation = newValue } }
    }
    var isSwitchingDecoder: Bool { reportedSwitchingDecoder }
    var stall: PlaybackStall? { reportedStall }
    var hasRenderedFirstFrame: Bool? { reportedFirstFrame }
    var failure: PlaybackFailure? { reportedFailure }
    func telemetry() -> PlaybackTelemetry? { reportedTelemetry }
    func resync() async -> PlayerResyncOutcome {
        let operation = locked { stored in
            stored.calls.append("resync")
            return stored.resyncOperation
        }
        return await operation?() ?? .succeeded
    }
    func reopenAfterBackground() async -> PlaybackReopenOutcome {
        locked { stored in
            stored.calls.append("reopen")
            return stored.reopenOutcome
        }
    }

    /// Set to make every load count as the engine writing its own display criteria, as AetherEngine does
    /// before it routes.
    var writesCriteriaOnLoad: Bool {
        get { locked { $0.writesCriteriaOnLoad } }
        set { locked { $0.writesCriteriaOnLoad = newValue } }
    }
    func decidedDisplayCriteria(since: ContinuousClock.Instant) -> Bool {
        locked { $0.criteriaDecidedAt.map { $0 >= since } ?? false }
    }
}
