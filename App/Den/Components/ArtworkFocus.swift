import SwiftUI

/// The **one** focus treatment for artwork — posters, episode/continue-watching stills, service tiles,
/// cast portraits. Every focusable piece of artwork in the app goes through `artworkFocus`, so the cue is
/// tuned here once instead of per card type; four cards each carrying their own scale/shadow is exactly how
/// they drifted apart (and how a change to one of them missed the other three).
///
/// The cue is a **border**, not a lift. A size change has no reference edge on busy poster art, and the
/// native `.card` treatment Apple relies on (parallax + specular sweep) isn't available on the paths that
/// ship — the `UICollectionView` focus-memory bridge owns focus, so a card can only scale. A thin,
/// high-contrast edge is what the eye resolves at 10 feet. The zoom stays, as a secondary cue.
///
/// Known limitation: the ring is drawn INSET, so its inner edge sits on the artwork and its contrast there
/// depends on the art. It is weakest on bright/white-backed images (a white service logo, a snowy still),
/// and under Reduce Motion — which drops the scale — that is the one state with no strong cue left. The fix
/// if it ever bites is a dark keyline immediately inside the white stroke, not a wider or brighter ring.
enum ArtworkFocus {
    /// Border width. Drawn INSET (`strokeBorder`), so it can never bleed into a neighbouring card, and its
    /// outer radius is the artwork's radius by construction. Constant, not scaled per card size — the eye
    /// judges line weight in visual angle, and viewing distance is fixed.
    static let ringWidth: CGFloat = 4
    /// Not pure white: at full strength a 4pt ring reads as a hard UI frame around the art rather than a
    /// highlight on it.
    static let ringColor = Color.white.opacity(0.9)
    /// Inset for anything drawn on the artwork's edge — rating badge, progress bar, "N min left" capsule —
    /// so it clears the ring instead of leaving a sliver of a channel against it.
    static let contentInset: CGFloat = 12
    /// Default zoom. Cards with more room around them (portraits, service tiles) pass a larger one.
    static let lift: CGFloat = 1.08
    static let animation: Animation = .easeOut(duration: 0.15)
}

extension View {
    /// Apply the shared artwork focus cue: the ring, the lift, and the shadow, on one timing curve.
    ///
    /// `shape` is the artwork's own clip shape (a `RoundedRectangle` at `PosterImage.cornerRadius` for
    /// posters and stills, a `Circle` for portraits) — the only thing that legitimately differs per type.
    /// Pass `lift: 1` where something else already does the zoom (the native `.card` button style).
    func artworkFocus<S: InsettableShape>(_ focused: Bool, shape: S,
                                          lift: CGFloat = ArtworkFocus.lift) -> some View {
        modifier(ArtworkFocusModifier(focused: focused, shape: shape, lift: lift))
    }
}

private struct ArtworkFocusModifier<S: InsettableShape>: ViewModifier {
    let focused: Bool
    let shape: S
    let lift: CGFloat
    /// Motion is the part Reduce Motion drops; the ring stands on its own, so focus stays legible either
    /// way — which the old scale-only cue could not offer at all (CC-11).
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            // Above the artwork's own overlays (badges, progress bars), so nothing sits on top of the ring.
            .overlay {
                shape.strokeBorder(ArtworkFocus.ringColor.opacity(focused ? 1 : 0),
                                   lineWidth: ArtworkFocus.ringWidth)
            }
            // Analytic shadow on a solid shape rather than rasterizing the entire card subtree off-screen.
            .background {
                shape.fill(.black)
                    .opacity(focused ? 1 : 0)
                    .shadow(color: .black.opacity(0.5), radius: 20, y: 12)
            }
            .scaleEffect(focused && !reduceMotion ? lift : 1)
            .animation(ArtworkFocus.animation, value: focused)
    }
}
