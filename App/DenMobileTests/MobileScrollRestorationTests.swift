@testable import Den
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit

@Suite("Mobile scroll restoration", .serialized)
@MainActor
struct MobileScrollRestorationTests {
    @Test("a mounted surface never writes the router live and saves its position when it disappears")
    func mountedSurfaceSavesOnlyOnDisappear() async throws {
        let router = MobileRouter()
        let harness = MobileScrollRestorationHarness()
        let key = "restoration-test:vertical"
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: MobileScrollRestorationHarnessView(
            router: router, harness: harness
        ))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // SwiftUI writes the bound position back on every scroll-state update. Bound to the router, those writes
        // redrew every surface reading it and never settled; the surface's own state must absorb them instead.
        try await Task.sleep(for: .milliseconds(300))
        #expect(router.savedScrollPosition(for: key) == nil, "a mounted surface must not write the router")

        harness.shown = false
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while router.savedScrollPosition(for: key) == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(router.savedScrollPosition(for: key) != nil, "a disappearing surface saves its position")
        #expect((router.settledScrollOffset(for: key) ?? .zero) == .zero, "an unscrolled surface stays at the top")
    }
}

@MainActor
@Observable
private final class MobileScrollRestorationHarness {
    var shown = true
}

private struct MobileScrollRestorationHarnessView: View {
    let router: MobileRouter
    let harness: MobileScrollRestorationHarness

    var body: some View {
        Group {
            if harness.shown {
                ScrollView {
                    LazyVStack {
                        ForEach(0..<200, id: \.self) { Text(verbatim: "Row \($0)").frame(height: 44) }
                    }
                }
                .mobileScrollRestoration("vertical")
                .mobileScrollNamespace("restoration-test")
            } else {
                Text(verbatim: "Gone")
            }
        }
        .environment(\.mobileRouter, router)
    }
}
