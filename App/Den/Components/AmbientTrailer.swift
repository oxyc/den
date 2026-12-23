import SwiftUI

/// The muted, looping trailer that plays BEHIND the detail hero art (VortX-style ambient motion). Purely
/// decorative: **never focusable, no hit-testing, hidden from accessibility**, so it stays out of the tvOS
/// focus engine. It renders the shared `TrailerPlayerModel`'s player (aspect-fill), cross-fading in only
/// once a real frame is on screen. When the source already carries a baked `clap` crop (den-reel), the
/// letterbox is stripped at the source and the manual zoom is skipped; legacy un-clapped trailers still get
/// the zoom crop. When the fullscreen trailer closes (`expanded` back to false) it reclaims the render.
struct AmbientTrailer: View {
    /// Optional so the hero can mount this view permanently and swap the player in when it resolves — a
    /// late trailer then never inserts a UIView into the ScrollView (which re-seated focus and scrolled the
    /// detail page down on landing). Nil = mounted but transparent, showing the still backdrop behind it.
    let model: TrailerPlayerModel?
    /// True while the fullscreen trailer is showing — don't fight it for the render; reclaim on collapse.
    var expanded = false
    /// Reveal as soon as the first real frame is on screen — the 0.6s cross-fade below is enough
    /// to keep it from popping in; no extra dwell before the fade.
    var revealDelay: Duration = .zero
    /// Zoom past aspect-fill to crop baked-in letterbox bars — most YouTube trailers ship 2.x:1 content in
    /// a 16:9 upload, so a plain fill still shows black top/bottom. 1.0 = no crop. Ignored once the source
    /// is confirmed pre-cropped (server-baked `clap`), where this zoom would double-crop into real picture.
    var zoom: CGFloat = 1.2

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    var body: some View {
        PlayerLayerView(
            player: model?.player,
            gravity: .resizeAspectFill,
            reclaim: !expanded,
            onFirstFrame: {
                Task { @MainActor in
                    try? await Task.sleep(for: revealDelay)
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) { visible = true }
                }
            })
            // Pre-cropped source (baked clap) already fills without bars — skip the zoom so we don't
            // double-crop; un-clapped legacy trailers still get the manual letterbox zoom.
            .scaleEffect(model?.contentPreCropped == true ? 1 : zoom)
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // Fade in on the first frame; fade back out to the still artwork once the trailer plays through
            // (or when there's no model yet). No `.id` on the model: the layer must PERSIST across nil→player
            // so resolving the trailer swaps the player in place instead of remounting the view.
            .opacity(visible && !(model?.ambientEnded ?? true) ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.6), value: model?.ambientEnded)
    }
}
