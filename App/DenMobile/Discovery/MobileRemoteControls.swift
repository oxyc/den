import DenKit
import DenLibraryClient
import SwiftUI

/// Native touch controls for a display-safe playback projection. Authorization and content coordinates stay in the shared
/// session; this view only reports deliberate taps back to the detail coordinator.
struct MobileRemoteControls: View {
    let playback: PairedLibrarySession.RemotePlayback
    let targets: [LibraryDeviceDirectory.Device]
    let isBusy: Bool
    let onControl: (MobilePlaybackModel.ControlIntent) -> Void
    let onTarget: (LibraryDeviceDirectory.Device) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label(playback.isLive() ? "Controlling \(targetName)" : "Recent playback on \(targetName)",
                      systemImage: "tv.fill")
                    .font(.headline)
                Spacer(minLength: 8)
                targetSwitcher
            }
            HStack(spacing: 14) {
                if playback.isLive() {
                    controlButton(.skip(seconds: -15), systemImage: "gobackward.15",
                                  label: "Skip back 15 seconds")
                }
                controlButton(.play, systemImage: "play.fill", label: "Play")
                if playback.isLive() {
                    controlButton(.pause, systemImage: "pause.fill", label: "Pause")
                    controlButton(.skip(seconds: 30), systemImage: "goforward.30",
                                  label: "Skip ahead 30 seconds")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(16)
        .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var targetSwitcher: some View {
        let alternatives = targets.filter { $0.id != playback.target.id }
        if playback.isLive(), !alternatives.isEmpty {
            Menu {
                ForEach(alternatives) { target in
                    Button {
                        onTarget(target)
                    } label: {
                        Label(MobilePlaybackModel.name(for: target), systemImage: "tv")
                    }
                }
            } label: {
                Label("Switch TV", systemImage: "airplayvideo")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(isBusy)
            .accessibilityHint("Starts this title on another linked TV")
        }
    }

    private func controlButton(
        _ intent: MobilePlaybackModel.ControlIntent,
        systemImage: String,
        label: String
    ) -> some View {
        Button { onControl(intent) } label: {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .tint(MobileTheme.accent)
        .disabled(isBusy)
        .accessibilityLabel(label)
        .accessibilityHint("Controls \(targetName)")
    }

    private var targetName: String { MobilePlaybackModel.name(for: playback.target) }
}
