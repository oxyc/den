import SwiftUI

/// The onboarding shown wherever discovery has no usable metadata source. Owner can repair the
/// household source directly; Kid and Visitor get an honest handoff to the PIN-gated profile switcher
/// instead of buttons whose Owner-only Settings routes silently reject them.
///
/// Copy stays truthful to what the app can actually connect *today* (a TMDB key, or a Plex/Jellyfin
/// server — both have real Settings destinations). Don't list a source with nowhere to send the user.
///
/// A build with no Den server lands here on first run (TMDB has no den-edge to borrow a key from), so the Owner copy
/// then says why and names what works without one: a TMDB key, Plex or Jellyfin, plugins by address, or a server of
/// their own in Advanced.
enum MetadataOnboarding {
    static func message(for mode: ProfileMode, serverConfigured: Bool = DenEdge.isConfigured()) -> String {
        guard mode == .owner else {
            return "Switch to the Owner profile to add a TMDB key or connect a Plex or Jellyfin server."
        }
        return serverConfigured
            ? "Add your TMDB key, or connect a Plex or Jellyfin server, in Settings."
            : "Den has no server set up yet. Add your TMDB key or connect a Plex or Jellyfin server to browse, and add "
                + "source plugins by address in Settings › Plugins. To link devices, add your own den-edge in "
                + "Settings › Advanced."
    }

    static func primaryLabel(for mode: ProfileMode) -> String {
        mode == .owner ? "Add TMDB key" : "Switch to Owner"
    }

    static func secondaryLabel(for mode: ProfileMode) -> String? {
        mode == .owner ? "Connect Plex or Jellyfin" : nil
    }

    @MainActor
    static func primaryAction(for mode: ProfileMode, router: Router) {
        if mode == .owner {
            router.openSettings(.tmdbKey)
        } else {
            router.selection = Router.profilesTag
        }
    }

    @MainActor
    static func secondaryAction(for mode: ProfileMode, router: Router) {
        guard mode == .owner else { return }
        router.openSettings(.servers)
    }
}
