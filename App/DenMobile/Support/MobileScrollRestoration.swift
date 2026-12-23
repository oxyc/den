import SwiftUI

private struct MobileScrollNamespaceKey: EnvironmentKey {
    static let defaultValue = "unscoped"
}

extension EnvironmentValues {
    fileprivate var mobileScrollNamespace: String {
        get { self[MobileScrollNamespaceKey.self] }
        set { self[MobileScrollNamespaceKey.self] = newValue }
    }
}

private struct MobileScrollRestorationModifier: ViewModifier {
    @Environment(\.mobileRouter) private var router
    @Environment(\.mobileScrollNamespace) private var namespace
    let component: String
    let initialEdge: Edge
    @State private var lastSettledOffset: CGPoint?
    /// The bound position is this surface's own state, a stable location. Bound straight to the router, every body
    /// handed SwiftUI a fresh Binding; SwiftUI applied it as a new scroll request and wrote the result back into the
    /// router, which redrew the body again — a main-thread loop that never settled.
    @State private var position: ScrollPosition

    init(component: String, initialEdge: Edge) {
        self.component = component
        self.initialEdge = initialEdge
        _position = State(initialValue: ScrollPosition(edge: initialEdge))
    }

    private var key: String { "\(namespace):\(component)" }

    @ViewBuilder func body(content: Content) -> some View {
        if let router {
            content
                .scrollPosition($position)
                .onScrollPhaseChange { previousPhase, phase, context in
                    let offset = context.geometry.contentOffset
                    // Accessibility/UI automation may animate a card into a tappable position immediately before
                    // its NavigationLink fires. That is navigation plumbing, not the user's settled reading point.
                    // Preserve the last user-driven idle offset so the pop returns to the exact pre-tap geometry.
                    if phase == .idle, previousPhase != .animating {
                        lastSettledOffset = offset
                        router.rememberSettledScrollOffset(offset, for: key)
                    }
                }
                .onAppear {
                    if let saved = router.savedScrollPosition(for: key) { position = saved }
                    guard let offset = router.settledScrollOffset(for: key) else { return }
                    lastSettledOffset = offset
                    position.scrollTo(point: offset)
                }
                .onDisappear {
                    // Navigation transitions emit a synthetic zero geometry while tearing down the root. The
                    // last idle point is authoritative; never replace it with that teardown geometry. Also
                    // reset the bound ScrollPosition: UIKit accessibility may have changed that binding while
                    // automatically scrolling a NavigationLink into a tappable position, even though the
                    // synthetic animation was deliberately excluded from the settled-offset record above.
                    if let lastSettledOffset {
                        router.rememberSettledScrollOffset(lastSettledOffset, for: key)
                        position.scrollTo(point: lastSettledOffset)
                    } else {
                        // A page that has never been user-scrolled produces no phase transition, so there is no
                        // point to record. Its authoritative position is still the declared initial edge. This
                        // specifically prevents an accessibility auto-scroll used to activate an offscreen link
                        // from becoming the page's first persisted position.
                        position = ScrollPosition(edge: initialEdge)
                    }
                    router.saveScrollPosition(position, for: key)
                }
        } else {
            content
        }
    }
}

extension View {
    /// Names every independently scrollable surface below this view. Include profile/title identity so restored
    /// offsets can never leak between profiles or unrelated detail pages.
    func mobileScrollNamespace(_ value: String) -> some View {
        environment(\.mobileScrollNamespace, value)
    }

    /// Persists the exact content point while this scene lives, including offsets inside partially visible cards.
    func mobileScrollRestoration(_ component: String, initialEdge: Edge = .top) -> some View {
        modifier(MobileScrollRestorationModifier(component: component, initialEdge: initialEdge))
    }
}
