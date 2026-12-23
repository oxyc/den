import SwiftUI

extension DetailView {
    /// A lane-owned recovery directly beside the related shelves. The rest of Detail remains usable, and a
    /// previously authoritative Other Versions row remains visible beneath this notice while its retry is held.
    @ViewBuilder var versionsRecoverySection: some View {
        if let model, model.versionsLookupFailed {
            HStack(spacing: 16) {
                Label(String(localized: "Other Versions couldn’t load."),
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
                if model.versionsLookupBusy {
                    ProgressView().accessibilityLabel("Trying again…")
                }
                Button("Retry") {
                    Task {
                        await model.retryVersions()
                        guard studioFocus == .versionsRetry, self.model === model else { return }
                        await Task.yield()
                        if model.versionsLookupFailed {
                            studioFocus = .versionsRetry
                        } else {
                            heroFocus = .play
                        }
                    }
                }
                .focused($studioFocus, equals: .versionsRetry)
                .accessibilityIdentifier("detail_versions_retry")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("detail_versions_failure")
        }
    }
}
