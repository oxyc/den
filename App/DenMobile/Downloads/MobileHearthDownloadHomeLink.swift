import DenLibraryClient
import SwiftUI

/// Home links to the authoritative durable graph without rebuilding title cards from opaque target references.
struct MobileHearthDownloadHomeLink: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    let library: LibraryModel

    var body: some View {
        NavigationLink {
            MobileDownloadsView(state: state, session: session, library: library)
                .mobilePresentationRoute()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: session.jobDownloads.contains { $0.state == .active || $0.state == .queued }
                      ? "arrow.down.circle.fill" : "checkmark.circle.fill")
                VStack(alignment: .leading, spacing: 3) {
                    Text("Downloads").font(.headline)
                    Text(
                        session.jobDownloads.count == 1
                            ? "1 saved item"
                            : "\(session.jobDownloads.count) saved items"
                    )
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20).padding(.vertical, 15)
            .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
            .padding(.horizontal, 16)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mobile_hearth_downloads_home")
    }
}
