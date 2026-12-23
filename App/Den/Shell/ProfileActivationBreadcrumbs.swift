import DenKit
import Foundation

/// Bounded, privacy-minimised live evidence for the persistent-profile launch waterfall.
///
/// One activation can emit only begin, each of the four ordered stages once, and one terminal event. Starting a
/// replacement retires the previous authority synchronously; late stage or terminal calls from that work are inert.
@MainActor
final class ProfileActivationBreadcrumbs {
    enum Stage: String, CaseIterable, Sendable {
        case savedDirectory = "saved directory"
        case householdSync = "household sync"
        case sessions
        case selectedProfile = "open selected profile"
    }

    enum Outcome: String, Sendable {
        case succeeded
        case failed
        case cancelled
        case retired
    }

    enum Event: Equatable, Sendable {
        case began
        case entered(Stage, elapsedMs: Int)
        case ended(Outcome, lastStage: Stage?, elapsedMs: Int)

        var message: String {
            switch self {
            case .began:
                return "launch: profile activation began"
            case let .entered(stage, elapsedMs):
                return "launch: profile activation entered \(stage.rawValue) at \(elapsedMs)ms"
            case let .ended(outcome, lastStage, elapsedMs):
                let stage = lastStage?.rawValue ?? "none"
                return "launch: profile activation \(outcome.rawValue) at \(stage) after \(elapsedMs)ms"
            }
        }
    }

    typealias Authority = UInt64

    private struct Active {
        let authority: Authority
        let started: ContinuousClock.Instant
        var lastStage: Stage?
    }

    private var nextAuthority: Authority = 0
    private var active: Active?
    private let elapsed: @MainActor (ContinuousClock.Instant) -> Int
    private let report: @MainActor (Event) -> Void

    init(
        elapsed: @escaping @MainActor (ContinuousClock.Instant) -> Int = Perf.since,
        report: @escaping @MainActor (Event) -> Void = ProfileActivationBreadcrumbs.report
    ) {
        self.elapsed = elapsed
        self.report = report
    }

    var currentAuthority: Authority? { active?.authority }

    @discardableResult
    func begin() -> Authority {
        if let authority = active?.authority { finish(.retired, authority: authority) }
        nextAuthority &+= 1
        let authority = nextAuthority
        active = Active(authority: authority, started: .now, lastStage: nil)
        report(.began)
        return authority
    }

    /// Emits only forward transitions, which keeps log/signpost volume bounded even if a caller retries a stage.
    @discardableResult
    func enter(_ stage: Stage, authority: Authority) -> Bool {
        guard var current = active, current.authority == authority else { return false }
        if let previous = current.lastStage,
           let previousIndex = Stage.allCases.firstIndex(of: previous),
           let nextIndex = Stage.allCases.firstIndex(of: stage), nextIndex <= previousIndex {
            return false
        }
        current.lastStage = stage
        active = current
        report(.entered(stage, elapsedMs: elapsed(current.started)))
        return true
    }

    /// Returns false for a retired/replaced authority, so its caller cannot publish a second terminal result.
    @discardableResult
    func finish(_ outcome: Outcome, authority: Authority) -> Bool {
        guard let current = active, current.authority == authority else { return false }
        active = nil
        report(.ended(outcome, lastStage: current.lastStage, elapsedMs: elapsed(current.started)))
        return true
    }

    @discardableResult
    func retireCurrent() -> Bool {
        guard let authority = active?.authority else { return false }
        return finish(.retired, authority: authority)
    }

    private static func report(_ event: Event) {
        switch event {
        case .began:
            Perf.signposter.emitEvent("profile activation began")
        case .entered(.savedDirectory, _):
            Perf.signposter.emitEvent("profile activation saved directory")
        case .entered(.householdSync, _):
            Perf.signposter.emitEvent("profile activation household sync")
        case .entered(.sessions, _):
            Perf.signposter.emitEvent("profile activation sessions")
        case .entered(.selectedProfile, _):
            Perf.signposter.emitEvent("profile activation selected profile")
        case .ended(.succeeded, _, _):
            Perf.signposter.emitEvent("profile activation succeeded")
        case .ended(.failed, _, _):
            Perf.signposter.emitEvent("profile activation failed")
        case .ended(.cancelled, _, _):
            Perf.signposter.emitEvent("profile activation cancelled")
        case .ended(.retired, _, _):
            Perf.signposter.emitEvent("profile activation retired")
        }
        DenLog.shared.info(.perf, event.message)
    }
}
