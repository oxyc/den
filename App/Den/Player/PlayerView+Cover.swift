import SwiftUI

/// The cover over the picture — split from `PlayerView` so that file stays about the player screen.
extension PlayerView {
    /// What covers the picture: the wait for a source's first frame, or the engine moving the session onto
    /// another decoder. The second exists because AVKit is left holding the item the engine gave up on and
    /// draws its failure glyph over it, which reads as the source being broken when it is about to play.
    /// Nothing once a frame is up, and nothing over a failure, which has its own screen.
    enum Cover: Equatable { case loading, switchingDecoder }

    static func cover(_ model: PlayerModel) -> Cover? {
        guard model.errorMessage == nil else { return nil }
        if model.switchingDecoder { return .switchingDecoder }
        return model.videoConfirmed ? nil : .loading
    }

    @ViewBuilder
    func coverView(_ cover: Cover) -> some View {
        Color.black.ignoresSafeArea()
        VStack(spacing: 40) {
            ProgressView().tint(.white).scaleEffect(1.6)
                .accessibilityIdentifier("buffering_indicator")
                // A bare ProgressView announces nothing, so the wait reads as a dead screen.
                .accessibilityLabel(cover == .switchingDecoder ? "Switching decoder" : "Loading video")
            if cover == .switchingDecoder {
                // Announced by the indicator's label above.
                Text("Switching decoder…").font(.callout).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
    }
}
