import SwiftUI

/// A transient top-of-screen notice in a material capsule that auto-dismisses. The detail hero and the
/// season episode list each hand-rolled this same overlay (drifting in padding + duration).
private struct ToastModifier: ViewModifier {
    @Binding var notice: String?
    var seconds: Double
    var accessibilityID: String
    /// Under Reduce Motion the toast fades in place instead of dropping in from the top edge.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let notice {
                    Text(notice)
                        .font(.callout)
                        .padding(.horizontal, 28).padding(.vertical, 14)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 40)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                        .accessibilityIdentifier(accessibilityID)
                        .task(id: notice) {
                            // Announce it: the toast self-dismisses, so a VoiceOver user not focused on it
                            // would never learn it appeared.
                            AccessibilityNotification.Announcement(notice).post()
                            try? await Task.sleep(for: .seconds(seconds))
                            self.notice = nil
                        }
                }
            }
            .animation(.easeInOut, value: notice)
    }
}

extension View {
    /// Show `notice` as an auto-dismissing top toast (nil = hidden).
    /// A transient notice. It self-dismisses, so it is also ANNOUNCED — a VoiceOver user who isn't
    /// focused on it would otherwise never learn it appeared (the player's own toast already did this).
    func toast(_ notice: Binding<String?>, seconds: Double = 3, accessibilityID: String = "toast") -> some View {
        modifier(ToastModifier(notice: notice, seconds: seconds, accessibilityID: accessibilityID))
    }
}
