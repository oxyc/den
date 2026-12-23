import Foundation
import os

/// What one screen visit asked of the network, how quickly focus answered the remote (tvOS) or a frame followed a
/// touch (iPhone, iPad), and how often it crossed into den-core, for the `perf: screen …` line on every native client. Every count is from a closed set: no title, id, path, host or release
/// reaches it. Each record is one lock and an addition; `drain` hands over the visit and starts the next.
public final class VisitMeter: Sendable {
    public static let shared = VisitMeter()

    /// What a counted request asks for. Add-on and TMDB requests are counted where each client sends one, so a cache
    /// hit beneath the client counts too (it finishes at once, so it barely moves the in-flight peak).
    public enum RequestKind: String, CaseIterable, Sendable {
        case stream, prepare, catalog, details, externalIDs = "external_ids", other

        /// An add-on resource: the first path component past the add-on's base, as `AddonClient` names it.
        public init(addonResource: String) {
            switch addonResource {
            case "stream": self = .stream
            case "prepare": self = .prepare
            case "catalog": self = .catalog
            default: self = .other
            }
        }

        /// A TMDB path: `/movie/<id>` or `/tv/<id>` alone is a title's details, `…/external_ids` the IMDb bridge.
        public init(tmdbPath path: String) {
            let parts = path.split(separator: "/")
            if parts.last == "external_ids" {
                self = .externalIDs
            } else if parts.count == 2, parts[0] == "movie" || parts[0] == "tv" {
                self = .details
            } else {
                self = .other
            }
        }
    }

    /// Count, median, 95th percentile and maximum of millisecond samples. Percentiles are nearest-rank: the
    /// smallest sample with at least that share of the samples at or below it.
    public struct Latency: Equatable, Sendable {
        public let count: Int
        public let p50: Int
        public let p95: Int
        public let max: Int

        init(count: Int, p50: Int, p95: Int, max: Int) {
            self.count = count
            self.p50 = p50
            self.p95 = p95
            self.max = max
        }

        public init?(_ samples: [Int]) {
            guard !samples.isEmpty else { return nil }
            let sorted = samples.sorted()
            func rank(_ share: Double) -> Int {
                sorted[Swift.max(0, Int((share * Double(sorted.count)).rounded(.up)) - 1)]
            }
            count = sorted.count
            p50 = rank(0.5)
            p95 = rank(0.95)
            max = sorted[sorted.count - 1]
        }

        var text: String { "p50 \(p50)ms p95 \(p95)ms max \(max)ms" }
    }

    /// One screen visit's counts.
    public struct Visit: Equatable, Sendable {
        /// Focus moves of any cause: arrow presses, swipes, a held arrow repeating, focus set by the app.
        public var focusMoves = 0
        /// Arrow press to the focus update being committed, for the moves a press is known to have caused.
        public var focus: Latency?
        /// The same press to the first frame the display link starts after that commit.
        public var focusFrame: Latency?
        /// Touch screens: a finger coming down (a tap's or a scroll's) to the first frame started after the app
        /// received it, so how long the main thread kept the touch waiting.
        public var touches: Latency?
        public var requests: [RequestKind: Int] = [:]
        /// The most requests running at once during the visit, counting any still running from the visit before.
        public var maxInFlight = 0
        public var cancelled = 0
        public var syncCoreCalls = 0

        public var isEmpty: Bool { focusMoves == 0 && touches == nil && requests.isEmpty && syncCoreCalls == 0 }

        /// The line's parts. Never a parenthesis: `perf-ui-summary.sh` reads the hitch ratio from the last one.
        public var parts: [String] {
            var parts: [String] = []
            if focusMoves > 0 {
                var text = "focus \(focusMoves) moves"
                if let focus { text += ", \(focus.count) timed \(focus.text)" }
                if let focusFrame { text += ", to frame \(focusFrame.text)" }
                parts.append(text)
            }
            if let touches { parts.append("touches \(touches.count) \(touches.text)") }
            if !requests.isEmpty {
                let total = requests.values.reduce(0, +)
                let kinds = RequestKind.allCases.compactMap { kind in requests[kind].map { "\(kind.rawValue) \($0)" } }
                parts.append("requests \(total), max \(maxInFlight) in flight, \(cancelled) cancelled: "
                             + kinds.joined(separator: ", "))
            }
            if syncCoreCalls > 0 { parts.append("sync core \(syncCoreCalls) calls") }
            return parts
        }
    }

    /// Latency samples kept per visit; past it, moves are still counted but not timed.
    static let sampleCap = 4096

    private struct State {
        var focusMoves = 0
        var focus: [Int] = []
        var focusFrame: [Int] = []
        var touches: [Int] = []
        var inFlight = 0
        var maxInFlight = 0
        var requests: [RequestKind: Int] = [:]
        var cancelled = 0
        var syncCoreCalls = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    // MARK: Requests

    public func begin(_ kind: RequestKind) {
        state.withLock {
            $0.inFlight += 1
            $0.maxInFlight = max($0.maxInFlight, $0.inFlight)
            $0.requests[kind, default: 0] += 1
        }
    }

    public func end(cancelled: Bool) {
        state.withLock {
            $0.inFlight = max(0, $0.inFlight - 1)
            if cancelled { $0.cancelled += 1 }
        }
    }

    /// Counts `operation` as one request of `kind` while it runs; a cancelled one also counts as cancelled.
    public func track<T>(_ kind: RequestKind, _ operation: () async throws -> T) async throws -> T {
        begin(kind)
        do {
            let value = try await operation()
            end(cancelled: false)
            return value
        } catch {
            end(cancelled: error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled)
            throw error
        }
    }

    // MARK: Focus

    /// Focus moved, for whatever reason.
    public func focusMoved() { state.withLock { $0.focusMoves += 1 } }

    /// A press-caused move: press to commit, in milliseconds.
    public func recordFocus(_ milliseconds: Int) {
        state.withLock { if $0.focus.count < Self.sampleCap { $0.focus.append(max(0, milliseconds)) } }
    }

    /// The same press to the first frame after the commit, in milliseconds.
    public func recordFocusFrame(_ milliseconds: Int) {
        state.withLock { if $0.focusFrame.count < Self.sampleCap { $0.focusFrame.append(max(0, milliseconds)) } }
    }

    /// A touch down to the next frame, in milliseconds.
    public func recordTouch(_ milliseconds: Int) {
        state.withLock { if $0.touches.count < Self.sampleCap { $0.touches.append(max(0, milliseconds)) } }
    }

    // MARK: den-core

    public func syncCoreCall() { state.withLock { $0.syncCoreCalls += 1 } }

    /// The visit so far, starting the next. Requests still running carry into the next visit's in-flight peak.
    public func drain() -> Visit {
        let taken = state.withLock { value in
            defer {
                value = State(inFlight: value.inFlight, maxInFlight: value.inFlight)
            }
            return value
        }
        var visit = Visit()
        visit.focusMoves = taken.focusMoves
        visit.focus = Latency(taken.focus)
        visit.focusFrame = Latency(taken.focusFrame)
        visit.touches = Latency(taken.touches)
        visit.requests = taken.requests
        visit.maxInFlight = taken.maxInFlight
        visit.cancelled = taken.cancelled
        visit.syncCoreCalls = taken.syncCoreCalls
        return visit
    }
}

/// Pairs a remote's arrow press with the focus move it caused. The press is stamped with its event time (when the
/// remote's press reached the system), so a main thread too busy to take the press counts toward the latency.
///
/// A press is paired with the first focus update moving its way after it, within `window` of the press reaching the
/// app; a press that moves nothing (the end of a row) expires, and a newer press replaces it. UIKit's focus engine may
/// handle a press before the app's own observer sees it, so a move committed between the press's event time and its
/// delivery is paired too. A move with no press (a swipe, a held arrow repeating, focus the app set) stays unpaired.
public struct FocusPressMatcher: Sendable {
    public enum Direction: Sendable { case up, down, left, right }

    public struct Match: Equatable, Sendable {
        public let pressedAt: Double
        public let committedAt: Double
        public var milliseconds: Int { Int(((committedAt - pressedAt) * 1000).rounded()) }
    }

    /// Seconds after delivery a press may still be paired: long enough for a main thread busy with the move itself.
    public static let window = 2.0

    private struct Press {
        let direction: Direction
        let pressedAt: Double
        let deliveredAt: Double
    }

    private var pending: Press?
    private var lastMove: (headings: Set<Direction>, at: Double)?

    public init() {}

    /// An arrow press, with its event time and when the app's observer received it (seconds, one clock).
    public mutating func press(_ direction: Direction, pressedAt: Double, deliveredAt: Double) -> Match? {
        if let move = lastMove, move.headings.contains(direction), move.at >= pressedAt, move.at <= deliveredAt {
            lastMove = nil
            pending = nil
            return Match(pressedAt: pressedAt, committedAt: move.at)
        }
        pending = Press(direction: direction, pressedAt: pressedAt, deliveredAt: deliveredAt)
        return nil
    }

    /// A focus update committed at `now`, moving in `headings` (empty for one the app set).
    public mutating func moved(_ headings: Set<Direction>, at now: Double) -> Match? {
        if let press = pending, now - press.deliveredAt > Self.window { pending = nil }
        guard let press = pending, headings.contains(press.direction) else {
            lastMove = (headings, now)
            return nil
        }
        pending = nil
        lastMove = nil
        return Match(pressedAt: press.pressedAt, committedAt: now)
    }
}
