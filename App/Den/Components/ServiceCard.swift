import DenKit
import NukeUI
import SwiftUI

/// A focusable streaming-service tile that pushes that service's catalog (SVC-1).
///
/// Shaped like `PersonCard` — artwork on top, name below, no plate behind it — because the artwork is the same
/// *kind* of thing. TMDB serves provider logos as **square app-icon images with their own baked-in backgrounds**
/// (white for Prime Video, teal for Disney+, black for HBO Max). An earlier version put that square inside a
/// wide dark tile next to the name: it read as a small mismatched square floating in a box, four different inner
/// backgrounds in one row, with the name truncating to "Amazon Prime…". Letting the logo BE the card removes the
/// second background entirely and matches how tvOS itself presents services.
///
/// The name still renders below, so a service whose mark is unfamiliar stays identifiable at 10 feet.
///
/// Focus comes from the hosting `FocusMemoryRow` cell (which owns focus + selection, since a `NavigationLink`
/// can't cross into UIKit) — so this renders plain and reacts to `focused`, like `PosterCard` in a row.
struct ServiceCard: View {
    let service: WatchService
    let images: TMDBImage
    /// Side of the square logo tile; the label below is allowed to be wider.
    var width: CGFloat = 150
    /// Focus state, supplied by the hosting `FocusMemoryRow` cell.
    var focused: Bool
    /// Country code shown under the name, ONLY when the same provider is picked in more than one country
    /// (SVC-2) — two tiles both reading "Netflix" are indistinguishable; "Netflix / FI" and "Netflix / US"
    /// are not. nil for the ordinary single-country case, where a suffix would just be noise.
    var caption: String?

    private var labelWidth: CGFloat { width * 1.35 }

    private var tile: some View {
        ServiceLogo(service: service, images: images, side: width, cornerRadius: 20, plated: true)
            // The shared artwork cue — a brand tile is as hard to pick out of a shelf as a poster is out of
            // a row. Lifts a little more than a poster: a square tile has more room around it.
            .artworkFocus(focused, shape: RoundedRectangle(cornerRadius: 20), lift: 1.12)
    }

    var body: some View {
        VStack(spacing: 10) {
            tile
            // Always legible at 10 feet — the focus cue is the scale, not dimming the name.
            Text(service.name)
                .font(.callout)
                .lineLimit(1)
                // Shrink a long name ("Amazon Prime Video") rather than truncating it to "Amazon Prime…" —
                // the name is the identification when a mark isn't recognised.
                .minimumScaleFactor(0.75)
                .foregroundStyle(.primary)
                .frame(width: labelWidth)
            if let caption {
                Text(caption)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: labelWidth)
        .padding(.top, 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(caption.map { "\(service.name), \($0)" } ?? service.name)
        .accessibilityIdentifier(caption.map { "service_\(service.id)_\($0)" } ?? "service_\(service.id)")
    }
}

/// A service's logo mark, or a lettered fallback when it has none. Shared by `ServiceCard` and the channel
/// page (header lockup + pinned bug) so they don't drift — one placeholder, one plate treatment.
struct ServiceLogo: View {
    let service: WatchService
    let images: TMDBImage
    var side: CGFloat
    var cornerRadius: CGFloat = 8
    /// Source width. w154 is at 1:1 by ~77pt, so a mark drawn bigger than that asks for more pixels.
    var size: TMDBImage.LogoSize = .w154
    /// Neutral plate + hairline behind the mark. TMDB serves these as square app icons with baked-in
    /// backgrounds, but some are transparent PNGs — a black mark (HBO Max) would otherwise vanish into
    /// the page. Over unpredictable content (a playing trailer) the caller adds a shadow too, which is
    /// what separates a white mark from a bright frame.
    var plated: Bool = false

    var body: some View {
        Group {
            if let url = images.logo(service.logoPath, size) {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image.resizable().scaledToFit()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: side, height: side)
        .background { if plated { RoundedRectangle(cornerRadius: cornerRadius).fill(.white.opacity(0.08)) } }
        .overlay { if plated { RoundedRectangle(cornerRadius: cornerRadius).stroke(.white.opacity(0.12), lineWidth: 1) } }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    /// A service with no artwork still needs a recognisable tile rather than a hole in the row.
    private var placeholder: some View {
        Text(service.name.prefix(2).uppercased())
            .font(.system(size: side * 0.34, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: side, height: side)
    }
}
