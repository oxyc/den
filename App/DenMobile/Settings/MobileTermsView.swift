import SwiftUI

struct MobileTermsView: View {
    var body: some View {
        List {
            term(
                "Den is a neutral media player.",
                "Den plays your own media servers (Jellyfin / Plex) and discovers titles via TMDB. "
                    + "It ships no content and no sources of its own."
            )
            term(
                "Addons are user-added.",
                "Den implements a neutral addon protocol. It bundles, presets, and recommends no addons. "
                    + "Any addon is one you add yourself by entering its URL."
            )
            term(
                "Den does not review or endorse addons.",
                "Addons are third-party services Den neither operates nor vets. Den simply plays a stream URL "
                    + "that a user-added addon returns."
            )
            term(
                "Addon developers and users are responsible for content.",
                "Addons must not facilitate access to content you are not authorized to access. You are responsible "
                    + "for ensuring your use complies with applicable law and the rights of content owners."
            )
        }
        .navigationTitle("Terms of Use")
    }

    private func term(_ heading: String, _ copy: String) -> some View {
        Section(heading) {
            Text(copy).foregroundStyle(.secondary)
        }
    }
}
