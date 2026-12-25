import DenKit
import QuartzCore

extension MobileSection {
    var performanceRoute: PerformanceAudit.Route {
        switch self {
        case .home: .home
        case .movies: .movies
        case .series: .series
        case .watchlist, .library, .watched, .downloads: .watchlist
        case .search: .search
        case .settings, .devices: .settings
        }
    }
}

extension MobileHomeView {
    /// Signals first paint to the paired session so control reconciliation can begin without waiting out the
    /// fallback delay, and closes a warm retained-tab transition on the next rendered frame.
    func signalFirstPaintAndWarmTransition(isWarm: Bool) {
        let session = state.pairedLibrarySession
        FrameHitchMonitor.shared.timeToNextFrame(from: CACurrentMediaTime()) { _ in
            session?.notePresentationPainted()
            if isWarm { ScreenMetrics.completeTransition(for: .home, detail: "retained") }
        }
    }
}
