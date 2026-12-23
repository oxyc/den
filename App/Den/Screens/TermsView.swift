import SwiftUI

/// Terms of Use (T1). Den is a neutral player: it ships and
/// recommends no addons, reviews none, and plays only what a user-added addon returns.
/// Content responsibility sits with the addon developer + the user.
struct TermsView: View {
    var body: some View {
        SettingsScreen("Terms of Use") {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                term("Den is a neutral media player.",
                     "Den plays your own media servers (Jellyfin / Plex) and discovers titles via TMDB. It ships no content and no sources of its own.")
                term("Addons are user-added.",
                     """
                     Den implements a neutral addon protocol. It bundles, presets, and recommends \
                     no addons. Any addon is one you add yourself by entering its URL.
                     """)
                term("Den does not review or endorse addons.",
                     """
                     Addons are third-party services Den neither operates nor vets. Den simply \
                     plays a stream URL that a user-added addon returns.
                     """)
                term("Addon developers and users are responsible for content.",
                     """
                     Addons must not facilitate access to content you are not authorized to access. \
                     You are responsible for ensuring your use complies with applicable law and the \
                     rights of content owners.
                     """)
                term("Attribution.") { CreditsText() }
            }
            .frame(maxWidth: 1100, alignment: .leading)
            // Only vertical padding — `SettingsScreen` already insets content horizontally by
            // `SettingsMetrics.edge`, so adding another 60 here double-indented the text past the title.
            .padding(.vertical, 24)
        }
        // Hold focus inside the screen (otherwise focus bounces to the tab bar and Menu exits the
        // app instead of popping); also lets the remote scroll the text.
        .retainsFocus()
        }
        .accessibilityIdentifier("terms_screen")
    }

    private func term(_ title: String, _ body: String) -> some View {
        term(title) { Text(body) }
    }

    private func term(_ title: String, @ViewBuilder body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            body().font(.body).foregroundStyle(.secondary)
        }
    }
}
