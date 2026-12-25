import DenKit
import QuartzCore
import SwiftUI

/// What each screen visit cost to draw, on the TV, iPhone and iPad alike: missed frames from the display link (sent
/// to den-edge with the screen's main-thread stalls) and, in a build that ships debug logs, how often its key views
/// recomputed `body` — one `perf: screen …` line per visit, written as the viewer leaves it. The line also carries
/// the visit's main-thread stalls, and `VisitMeter`'s focus latency, add-on/TMDB requests and den-core calls. The tvOS UI-test
/// rendering benchmark (`--render-benchmark`) gets the same line at notice level, which is how `make perf-ui` reads
/// its hitch ratios.
@MainActor
enum ScreenMetrics {
    private static var showing: PerformanceAudit.Route?
    private static var beneath: PerformanceAudit.Route?
    private static var routeSpan: Perf.Span?
    private static var transitionSpan: (route: PerformanceAudit.Route, span: Perf.Span)?
    private static var since = ContinuousClock.now
    private static let arguments = ProcessInfo.processInfo.arguments
    private static let benchmark = arguments.contains("--uitesting") && arguments.contains("--render-benchmark")
    private static let isTestRun = TestRunEdgeGuard.isTestRun(arguments: arguments,
                                                              environment: ProcessInfo.processInfo.environment)
    /// Whether visits are written to the log: a debug-log build, or the benchmark.
    static let logsVisits = DenLog.shared.logsDebug || benchmark
    /// Whether frames are measured at all: everywhere but test runs other than the benchmark.
    static let measures = !isTestRun || benchmark
    /// A benchmark that moves between screens (`--perf-journey tabs`) reports the whole journey as one visit under
    /// this name, so the frames of each switch count together rather than against whichever screen they landed on.
    /// It starts on the first arrival at `--perf-journey-from <route>`: what came before, launch included, is dropped.
    private static let journey = argument("--perf-journey")
    private static let journeyFrom = argument("--perf-journey-from")
    private static var journeyStarted = false

    private static func argument(_ flag: String) -> String? {
        guard benchmark, let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1)
        else { return nil }
        return arguments[index + 1]
    }

    /// The app is in front: measure frames, except in test runs other than the benchmark.
    static func foreground() {
        guard measures else { return }
        FrameHitchMonitor.shared.start()
        if routeSpan == nil, let showing { routeSpan = Perf.begin(signpostName(for: showing)) }
    }

    /// The route currently awaiting its tap-to-first-content transition completion, if any.
    static var activeTransitionRoute: PerformanceAudit.Route? { transitionSpan?.route }

    /// Starts the tap-to-first-content signpost interval for a route transition, discarding any superseded one.
    static func beginTransition(to route: PerformanceAudit.Route) {
        transitionSpan.map { Perf.discard($0.span) }
        transitionSpan = (route, Perf.begin("route: transition"))
    }

    /// Ends the in-flight transition interval when `route` publishes or paints its first content.
    static func completeTransition(for route: PerformanceAudit.Route, detail: String = "") {
        guard let current = transitionSpan, current.route == route else { return }
        transitionSpan = nil
        let suffix = detail.isEmpty ? route.rawValue : "\(route.rawValue) · \(detail)"
        Perf.end(current.span, suffix)
    }

    /// Discards any in-flight transition interval without logging it.
    static func cancelTransition() {
        transitionSpan.map { Perf.discard($0.span) }
        transitionSpan = nil
    }

    static func enter(_ route: PerformanceAudit.Route) {
        guard route != showing else { return }
        if transitionSpan == nil, route == .title || route == .person || route == .player {
            beginTransition(to: route)
        } else if transitionSpan?.route == route, route == .search {
            FrameHitchMonitor.shared.timeToNextFrame(from: CACurrentMediaTime()) { _ in
                completeTransition(for: .search, detail: "drawn")
            }
        }
        if journey != nil {
            if !journeyStarted, route.rawValue == journeyFrom {
                _ = FrameHitchMonitor.shared.drain()
                _ = RenderCount.drain()
                _ = VisitMeter.shared.drain()
                since = .now
                journeyStarted = true
            }
            showing = route
            return
        }
        let drawn = FrameHitchMonitor.shared.drain()
        logVisit(drawn, stalls: PerformanceAudit.enter(route, drawn: drawn))
        routeSpan.map(Perf.discard)
        beneath = showing
        showing = route
        routeSpan = Perf.begin(signpostName(for: route))
    }

    /// A covering screen (the player) closed: back to the one beneath it.
    static func leave(_ route: PerformanceAudit.Route) {
        guard route == showing else { return }
        let drawn = FrameHitchMonitor.shared.drain()
        logVisit(drawn, stalls: PerformanceAudit.leave(route, drawn: drawn))
        routeSpan.map(Perf.discard)
        showing = beneath ?? .other
        routeSpan = showing.map { Perf.begin(signpostName(for: $0)) }
    }

    /// The app is leaving the foreground: report the current screen so far and stop measuring until it is back.
    static func background() {
        FrameHitchMonitor.shared.stop()
        let drawn = FrameHitchMonitor.shared.drain()
        logVisit(drawn, stalls: PerformanceAudit.flushStalls(drawn: drawn))
        routeSpan.map(Perf.discard)
        routeSpan = nil
        cancelTransition()
    }

    /// Static names keep route intervals privacy-safe and make them searchable in Instruments exports.
    private static func signpostName(for route: PerformanceAudit.Route) -> StaticString {
        switch route {
        case .home: "screen: home"
        case .movies: "screen: movies"
        case .series: "screen: series"
        case .watchlist: "screen: watchlist"
        case .title: "screen: title"
        case .search: "screen: search"
        case .settings: "screen: settings"
        case .player: "screen: player"
        case .person: "screen: person"
        case .other: "screen: other"
        }
    }

    /// `stalls` is the screen's main-thread stalls as `[count, total ms, longest ms]`, from `PerformanceAudit`'s
    /// ledger; nil when it had none.
    private static func logVisit(_ drawn: PerformanceAudit.Frames?, stalls: [UInt32]? = nil) {
        let renders = RenderCount.drain()
        let visit = VisitMeter.shared.drain()
        let elapsed = Perf.since(since)
        since = .now
        guard let showing, logsVisits, drawn != nil || !renders.isEmpty || !visit.isEmpty || stalls != nil,
              journey == nil || journeyStarted else { return }
        var parts: [String] = []
        if let drawn {
            parts.append("frames \(drawn.delivered), missed \(drawn.missed), hitch \(drawn.hitchMs)ms "
                         + "(\(String(format: "%.1f", drawn.hitchRatio))ms/s), "
                         + "longest \(drawn.longestMs)ms")
        }
        if let stalls, stalls.count == 3 {
            parts.append("stalls \(stalls[0]), \(stalls[1])ms total, longest \(stalls[2])ms")
        }
        parts += visit.parts
        if !renders.isEmpty {
            parts.append("renders " + renders.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
                .joined(separator: ", "))
        }
        // Notice in the benchmark: the simulator keeps info lines in memory only, and drops the early ones of a run.
        DenLog.shared.log(benchmark ? .notice : .debug, .perf,
                          "screen \(journey ?? showing.rawValue) \(elapsed)ms — " + parts.joined(separator: " · "))
    }
}

/// Frame intervals from a display link into a `FrameMeter`, while the app is in the foreground. Each callback
/// reads two timestamps and does a few additions on the main thread; nothing is logged per frame. It only sees
/// frames the main thread was late to start (commit hitches), not ones the render server dropped.
@MainActor
final class FrameHitchMonitor: NSObject {
    static let shared = FrameHitchMonitor()
    private var link: CADisplayLink?
    private var meter = PerformanceAudit.FrameMeter()
    private var awaitingFrame: [(from: CFTimeInterval, record: (Int) -> Void)] = []

    /// Hands `record` the milliseconds from `eventTime` (an input event's timestamp, `CACurrentMediaTime` seconds)
    /// to the target display time of the next frame the main thread starts. Dropped unrun when measuring stops, so a
    /// frame after a return to the foreground is never charged to it.
    func timeToNextFrame(from eventTime: CFTimeInterval, _ record: @escaping (Int) -> Void) {
        guard link != nil else { return }
        awaitingFrame.append((eventTime, record))
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        meter.pause()
        awaitingFrame.removeAll()
    }

    func drain() -> PerformanceAudit.Frames? { meter.drain() }

    @objc private func frame(_ link: CADisplayLink) {
        meter.frame(at: link.timestamp, budget: link.targetTimestamp - link.timestamp)
        guard !awaitingFrame.isEmpty else { return }
        for waiting in awaitingFrame {
            waiting.record(Int(((link.targetTimestamp - waiting.from) * 1000).rounded()))
        }
        awaitingFrame.removeAll()
    }
}

/// How often key views recompute `body` during a screen visit. Counting is on only when visits are logged (a
/// debug-log build, the benchmark) or a render-count test turns it on; otherwise each call is one flag check.
@MainActor
enum RenderCount {
    static var enabled = ScreenMetrics.logsVisits
    private static var counts: [String: Int] = [:]

    static func tick(_ view: String) {
        guard enabled else { return }
        counts[view, default: 0] += 1
    }

    static func drain() -> [String: Int] {
        defer { counts.removeAll(keepingCapacity: true) }
        return counts
    }

    /// The Homes between `onAppear` and `onDisappear`, oldest first. A count that tests attribute to the wrong Home
    /// (one a previous test left on screen) shows up here as more than one entry.
    private(set) static var homesOnScreen: [String] = []

    /// Debug builds only: Home appears before a render-count test turns counting on, so `enabled` can't gate this.
    static func homeAppeared(_ owner: String) {
#if DEBUG
        if !homesOnScreen.contains(owner) { homesOnScreen.append(owner) }
#endif
    }

    static func homeDisappeared(_ owner: String) {
#if DEBUG
        homesOnScreen.removeAll { $0 == owner }
#endif
    }
}

private struct RenderOwnerKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    /// Names the Home a view is drawn under, so a render count says which Home produced it.
    var renderOwner: String {
        get { self[RenderOwnerKey.self] }
        set { self[RenderOwnerKey.self] = newValue }
    }
}

extension View {
    /// Counts an evaluation of the enclosing `body` under `name`; call it inside `body`. Returns the view unchanged.
    func countsRenders(_ name: String) -> Self {
        RenderCount.tick(name)
        return self
    }

    /// Tells the performance report which screen is showing, so main-thread stalls and missed frames are counted
    /// against it. It fires on push and again on the way back. `covering` is for a screen presented over another
    /// (the player), whose closing doesn't make the one underneath appear again.
    func performanceRoute(_ route: PerformanceAudit.Route, covering: Bool = false) -> some View {
        onAppear { ScreenMetrics.enter(route) }
            .onDisappear { if covering { ScreenMetrics.leave(route) } }
    }
}
