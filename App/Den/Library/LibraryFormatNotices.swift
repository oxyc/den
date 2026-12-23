import SwiftUI

extension View {
    /// What the TV says about the shared library's format (den-spec wire/library-v4.md §10, §13): a standing banner
    /// while this TV can't use the library as it is — a newer build's format, or a switch to v4 that failed and left
    /// it read-only, since nothing syncs until it clears — and the toast on the TV that converted it.
    func libraryFormatNotices(_ status: LibraryFormatStatus, updated: Binding<String?>,
                              visible: Bool = true) -> some View {
        overlay(alignment: .bottom) {
            if visible, !status.blocksContent, let notice = status.notice {
                Label(notice, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    .padding(.horizontal, 24).padding(.vertical, 12)
                    .background(.ultraThinMaterial, in: Capsule())
                    // Above the download toast (180), so the bottom notices stack instead of overlapping.
                    .padding(.bottom, 250)
                    .accessibilityIdentifier("library_format_banner")
            }
        }
        .toast(visible ? updated : .constant(nil), seconds: 6, accessibilityID: "library_notice")
    }
}

/// The terminal state for a library whose wire minimum is newer than this build. Replacing the tabs (rather than
/// covering them with a banner) also removes their focus targets, so cached Owner activity cannot remain usable.
struct LibraryUpdateRequiredView: View {
    @FocusState private var holdsFocus: Bool

    var body: some View {
        ContentUnavailableView {
            Label("Library update required", systemImage: "arrow.down.app.fill")
        } description: {
            Text("Update Den on this Apple TV to keep using this library.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focused($holdsFocus)
        .defaultFocus($holdsFocus, true)
        .accessibilityIdentifier("library_update_required")
    }
}
