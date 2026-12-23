import DenKit
import SwiftUI

/// A focusable circular profile that pushes the person's filmography. Uses a **bare**
/// button style (renders only the label — no plate/background of its own) plus
/// `focusEffectDisabled`, so the *only* focus cue is the circle's scale + ring. No
/// rectangle behind the round portrait.
///
/// When `staticFocus` is set, the card renders **without** a button — it's hosted in a
/// `FocusMemoryRow` cell that owns focus + selection, and the portrait reacts to that focus.
struct PersonCard: View {
    let id: TMDBID
    let name: String
    let subtitle: String
    let profilePath: String?
    let images: TMDBImage
    var width: CGFloat = 180
    /// When set, a `Button` runs this instead of a `NavigationLink`.
    var onSelect: (() -> Void)?
    /// When non-nil, render plain (no button) and take focus from the hosting cell.
    var staticFocus: Bool?

    @FocusState private var isFocused: Bool
    private var focused: Bool { staticFocus ?? isFocused }

    private var portrait: some View {
        PosterImage(url: images.profile(profilePath), title: name, aspect: 1)
            .frame(width: width, height: width)
            .clipShape(Circle())
            .artworkFocus(focused, shape: Circle(), lift: 1.12)
    }

    var body: some View {
        VStack(spacing: 10) {
            if staticFocus != nil {
                portrait
            } else {
                Group {
                    if let onSelect {
                        Button(action: onSelect) { portrait }
                    } else {
                        NavigationLink(value: PersonRoute(id: id)) { portrait }
                    }
                }
                .buttonStyle(BareButtonStyle())
                .focusEffectDisabled()
                .focused($isFocused)
                .accessibilityIdentifier("person_\(id.rawValue)")
                .accessibilityLabel(subtitle.isEmpty ? name : "\(name), \(subtitle)")
            }

            VStack(spacing: 2) {
                // Always legible at 10 feet — the focus cue is the scale + ring, not dimming
                // the name (a dimmed gray name is unreadable from the couch).
                Text(name).font(.callout).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(.primary)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: width)   // match the card width — name was overflowing + overlapping neighbours
        }
        .frame(width: width)
        .padding(.top, 12)
    }
}
