import DenKit
import SwiftUI

/// The taste-rating control — Dislike · Like · Love (feeds the reco exclude-set + genre
/// profile; V2-14 + V2-15). "Seen" is a separate action on Detail, not a rating.
///
/// Bare icons: **active** = a filled glyph; the **pill appears only on focus** (the focus
/// cue), with the action's name as a caption below. No persistent pill chrome.
struct ReactionControl: View {
    let item: MediaItem
    @Environment(AppModel.self) private var app
    @State private var current: Reaction?
    @FocusState private var focused: Reaction?

    private struct Option: Identifiable {
        let reaction: Reaction
        let icon: String
        let label: String
        let activeColor: Color
        var id: Reaction { reaction }
    }
    private let options: [Option] = [
        Option(reaction: .dislike, icon: "hand.thumbsdown", label: "Not for me", activeColor: .orange),
        Option(reaction: .like, icon: "hand.thumbsup", label: "Like", activeColor: .green),
        Option(reaction: .love, icon: "heart", label: "Love", activeColor: .red),
    ]

    var body: some View {
        HStack(spacing: 36) {
            ForEach(options) { option in
                reactionButton(option)
            }
        }
        .task { current = app.library.reaction(for: item.identifier) }
    }

    private func reactionButton(_ option: Option) -> some View {
        let isActive = current == option.reaction
        let isFocused = focused == option.reaction
        // Active → the reaction's semantic colour (love = red, like = green, dislike = orange);
        // otherwise a tonal shift on focus.
        let tint: Color = isActive ? option.activeColor : (isFocused ? .primary : .secondary)
        return Button {
            Task {
                let next = isActive ? nil : option.reaction
                await app.library.react(item, next)
                current = next
            }
        } label: {
            VStack(spacing: 8) {
                Image(systemName: isActive ? "\(option.icon).fill" : option.icon)
                    .font(.system(size: 28))
                    .frame(width: 64, height: 56)
                    .background { if isFocused { Capsule().fill(.white.opacity(0.18)) } }
                // The label is the focus caption — only the focused reaction names itself (compact
                // icons otherwise). A fixed-height slot keeps the row from reflowing as focus moves.
                ZStack { if isFocused { Text(option.label).font(.caption.weight(.medium)) } }
                    .frame(height: 22)
                    // The caption only exists for sighted focus; VoiceOver gets the same word from the
                    // button's label below, and reading it twice (or only when focused) is worse.
                    .accessibilityHidden(true)
            }
            .foregroundStyle(tint)
        }
        .buttonStyle(BareButtonStyle())
        .focusEffectDisabled()
        .focused($focused, equals: option.reaction)
        .scaleEffect(isFocused ? 1.1 : 1)
        .accessibilityIdentifier("reaction_\(option.reaction.rawValue)")
        // Icon-only until focused, so without this VoiceOver announces the SF Symbol name ("hand thumbs
        // up") instead of the action (AC2). `.isSelected` already carries the on/off state.
        .accessibilityLabel(option.label)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .animation(.easeOut(duration: 0.12), value: isFocused)
        .animation(.easeOut(duration: 0.12), value: isActive)
    }
}
