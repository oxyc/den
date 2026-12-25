import DenKit
import DenLibraryClient
import QuartzCore
import SwiftUI

/// Settings' first-content and settled signposts. Settings draws synchronously, so first content is its appearing
/// to the next display frame; it has settled once it lists everything it will show: a local library at once, a
/// paired household once its session is ready.
private struct MobileSettingsSignposts: ViewModifier {
    let state: MobileAppState
    @State private var firstContent: Perf.Span?
    @State private var settled: Perf.Span?

    private var isSettled: Bool {
        guard let session = state.pairedLibrarySession else { return true }
        return session.status == .ready
    }

    func body(content: Content) -> some View {
        content
            .onAppear(perform: begin)
            .onChange(of: isSettled) { _, ready in
                guard ready, let settled else { return }
                Perf.end(settled, "session ready")
                self.settled = nil
            }
            .onDisappear {
                firstContent.map(Perf.discard)
                firstContent = nil
                settled.map(Perf.discard)
                settled = nil
            }
    }

    private func begin() {
        firstContent.map(Perf.discard)
        firstContent = Perf.begin("settings: first content")
        // Never called back while frames aren't measured (test runs); the span is discarded on disappear then.
        FrameHitchMonitor.shared.timeToNextFrame(from: CACurrentMediaTime()) { _ in
            guard let span = firstContent else { return }
            Perf.end(span, "drawn")
            ScreenMetrics.completeTransition(for: .settings, detail: "drawn")
            firstContent = nil
        }
        settled.map(Perf.discard)
        let span = Perf.begin("settings: settled")
        if isSettled {
            Perf.end(span, "ready on appear")
            settled = nil
        } else {
            settled = span
        }
    }
}

extension View {
    /// Times Settings' first content and settling, for Instruments' Points of Interest.
    func settingsSignposts(state: MobileAppState) -> some View {
        modifier(MobileSettingsSignposts(state: state))
    }
}
