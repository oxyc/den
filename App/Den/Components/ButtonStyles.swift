import SwiftUI

/// Renders the label only — no focus/pressed plate of its own (the caller draws its own focus
/// cue: a scale, a ring, a pill). Shared (UI-04) by `PersonCard` and `ReactionControl`, which
/// each used to declare a private copy.
struct BareButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

extension View {
    /// Signal that a control the user may be focused on is working, **without `.disabled`**.
    /// On tvOS a disabled button is unfocusable, so disabling the button the moment it's tapped
    /// dumps focus onto a neighbouring control mid-action. Dim to show progress instead and keep
    /// the control focusable; re-entry is guarded in the action (`guard busy == nil`).
    func busyDimmed(_ busy: Bool) -> some View {
        opacity(busy ? 0.55 : 1)
    }

    /// Apply a modifier only when a value exists. For modifiers that must be ABSENT rather than empty —
    /// `.contextMenu` with no items still swallows a long-press and pops an empty menu.
    @ViewBuilder
    func ifLet<T, Content: View>(_ value: T?,
                                 @ViewBuilder transform: (Self, T) -> Content) -> some View {
        if let value { transform(self, value) } else { self }
    }
}
