import SwiftUI

extension View {
    /// A dimming cover + spinner over a still while its stream resolves (so tapping gives feedback without
    /// reflowing the row). Shared by the Continue Watching cards and the season episode rows, which drew
    /// this identical overlay.
    func resolvingCover(_ resolving: Bool) -> some View {
        overlay {
            if resolving {
                ZStack {
                    Color.black.opacity(0.45)
                    ProgressView().tint(.white)
                }
                .clipShape(RoundedRectangle(cornerRadius: PosterImage.cornerRadius))
            }
        }
    }

    /// The still thumbnails' focus cue — `artworkFocus` with the still's own clip shape, so Continue
    /// Watching and the season episode rows stay identical to the posters. Each caller passes its own
    /// `scale` (a small carousel card lifts less than a big list-row still); everything else is shared.
    func stillFocusLift(_ focused: Bool, scale: CGFloat) -> some View {
        artworkFocus(focused, shape: RoundedRectangle(cornerRadius: PosterImage.cornerRadius), lift: scale)
    }
}
