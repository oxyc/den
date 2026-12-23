import DenKit
import DenLibraryClient
import SwiftUI

/// Display-safe active/recent playback projection and global controls from the authenticated paired session.
///
/// The view receives projected devices and an exact local receipt; it never handles household play keys. A receipt
/// is published only while the active profile log has one unambiguous exact target/content binding.
struct MobilePlaybackStatusView: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    let library: LibraryModel
    @Environment(\.locale) private var locale

    private var context: MobileContentContext { MobileContentContext(state: state, library: library) }

    var body: some View {
        Section {
            LabeledContent {
                Text(MobilePlaybackStatus.availability(session.playTargets.count, locale: locale))
            } label: {
                Label("Available TVs", systemImage: "play.tv")
            }
            .accessibilityIdentifier("settings_playback_targets")

            if let playback = session.remotePlayback {
                if canControl(playback) {
                    MobileRemotePlaybackWidget(
                        state: state, session: session, library: library,
                        playback: playback, controlPlayback: playback, showsContentTitle: true
                    )
                    .listRowInsets(EdgeInsets())
                    .accessibilityIdentifier("settings_last_play_content")
                } else {
                    LabeledContent(
                        playback.isLive() ? "Now playing on" : "Recent playback on",
                        value: MobilePlaybackStatus.targetName(playback.target)
                    )
                }
            }
        } header: {
            Text("Remote playback")
        } footer: {
            Text("Playing status comes from fresh progress in this profile’s encrypted library. "
                 + "A paused target remains controllable for 10 minutes; controls disappear when recent targets "
                 + "are ambiguous or title coordinates change.")
        }
    }

    private func canControl(_ playback: PairedLibrarySession.RemotePlayback) -> Bool {
        context.isCurrent(in: state, library: library)
            && state.pairedLibrarySession === session
            && session.library === library
            && session.remotePlayback == playback
            && playback.isControllable()
            && session.playTargets.contains {
                $0.id == playback.target.id && $0.controlVersion.map({ $0 >= 1 }) == true
            }
    }
}

enum MobilePlaybackStatus {
    static func availability(_ count: Int, locale: Locale = Locale(identifier: "en")) -> String {
        switch count {
        case ...0: MobileLocalization.string("None", locale: locale)
        default: MobileLocalization.format("%d available", locale: locale, count)
        }
    }

    static func targetName(_ target: LibraryDeviceDirectory.Device) -> String {
        let name = target.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Linked TV" : name
    }

    static func content(title: String, season: Int?, episode: Int?) -> String {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = cleaned.isEmpty ? "Untitled" : cleaned
        guard let season, let episode else { return name }
        return "\(name) · \(EpisodeCoord.label(season: season, episode: episode))"
    }
}
