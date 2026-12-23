import Nuke
import NukeUI
import SwiftUI

/// Full-bleed backdrop image behind the detail hero — the permanent base the ambient trailer cross-fades
/// over. Aspect-fill; the caller controls safe-area bleed.
struct DetailBackdrop: View {
    let url: URL?
    /// True when `url` is a **poster** standing in for a title with no backdrop. Aspect-fill scales a 2:3
    /// image to cover a full-screen landscape frame, which magnifies it several times over and leaves a
    /// giant crop of the middle band — the hero reads as one enormous piece of artwork. Blurring turns that
    /// magnification into an ambient wash of the title's own colours instead, which is what the fallback
    /// was for. (Slightly overscaled first: a blur samples past its edges and would otherwise feather.)
    var isPortraitFallback = false
    /// A hero backdrop (billboard / detail) on a 4K display: loaded through the separate full-resolution
    /// pipeline and downsampled to the screen, so a TMDB original never lands in the poster cache at its
    /// source size. Ignored below 4K.
    var hero = false
    /// A smaller copy, already in the shared cache, drawn while the full-resolution image loads.
    var placeholder: URL?
    @Environment(\.displayScale) private var displayScale

    private var fullResolution: Bool {
        hero && DenImagePipeline.isUHD(displayScale: displayScale) && !isPortraitFallback
    }

    var body: some View {
        // The image is an OVERLAY on a flexible base, never a sizing child. `aspectRatio(.fill)` reports the
        // size that COVERS the proposal — for a 16:9 backdrop that's the proposal itself, but for a 2:3
        // poster standing in for a missing backdrop it's 1.5× the width in height, and as a direct child of
        // the hero's ZStack that grew the whole page: the ScrollView became 2640pt tall, the hero's
        // `containerRelativeFrame(.vertical)` measured that instead of the screen, and the title/buttons
        // landed ~1300pt below the viewport. `.clipped()` doesn't help — it clips drawing, not layout.
        Color.black
            .overlay {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image.resizable().scaledToFill()
                            .blur(radius: isPortraitFallback ? 40 : 0)
                            .scaleEffect(isPortraitFallback ? 1.15 : 1)
                    } else if fullResolution, let placeholder {
                        LazyImage(url: placeholder) { $0.image?.resizable().scaledToFill() }
                    }
                }
                .pipeline(fullResolution ? DenImagePipeline.hero : .shared)
                .processors(fullResolution ? [.resize(width: 3840, unit: .pixels)] : [])
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            // Scenery behind the title, which is spoken by the header in front of it.
            .accessibilityHidden(true)
    }
}

/// Legibility gradient over the hero: a light top dim so any text reads, ramping to FULL black at the
/// bottom so the trailer/backdrop fades out cleanly into the (black) content below the fold.
struct HeroScrim: View {
    var body: some View {
        LinearGradient(
            stops: [
                .init(color: .black.opacity(0.10), location: 0.0),
                .init(color: .black.opacity(0.25), location: 0.40),
                .init(color: .black.opacity(0.70), location: 0.65),
                .init(color: .black.opacity(0.95), location: 0.90),
                .init(color: .black, location: 1.0),
            ],
            startPoint: .top, endPoint: .bottom)
    }
}
