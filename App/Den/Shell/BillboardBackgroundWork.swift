import SwiftUI

/// Whether a retained billboard may rotate, resolve or warm trailers. Root supplies this from the exact
/// player-cover binding; the default keeps previews working in isolated previews and tests.
private struct BillboardBackgroundWorkAllowedKey: EnvironmentKey {
    static let defaultValue = true
}

/// Whether the tab a view sits in is the selected one. Root sets it per tab; the default (true) covers screens
/// outside the tab shell and previews.
private struct TabOnScreenKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var billboardBackgroundWorkAllowed: Bool {
        get { self[BillboardBackgroundWorkAllowedKey.self] }
        set { self[BillboardBackgroundWorkAllowedKey.self] = newValue }
    }

    var tabOnScreen: Bool {
        get { self[TabOnScreenKey.self] }
        set { self[TabOnScreenKey.self] = newValue }
    }
}

@MainActor
enum BillboardBackgroundWork {
    /// One policy seam shared by Root's environment and the regression test. A full-screen player means the
    /// billboard underneath it is invisible, so it gets no timer, resolve, prepare or media work.
    static func allowed(playerPresented: Bool) -> Bool { !playerPresented }

    /// The rule for a title page's ambient trailer, which outlives the player cover the same way a billboard does:
    /// while the player is up the trailer holds no player item, and it gets it back when the player goes.
    static func apply(allowed: Bool, to trailer: TrailerPlayerModel?) {
        if allowed {
            trailer?.restoreAfterCover()
        } else {
            trailer?.releaseUnderCover()
        }
    }

    /// Keep the side-effect boundary testable: denied work never enters the closure that hydrates the next
    /// slide, resolves its trailer, or asks the trailer service to prepare media.
    @discardableResult
    static func performIfAllowed(_ allowed: Bool, _ operation: () async -> Void) async -> Bool {
        guard allowed else { return false }
        await operation()
        return true
    }
}
