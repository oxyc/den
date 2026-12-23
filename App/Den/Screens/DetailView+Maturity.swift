import DenKit
import SwiftUI

extension DetailView {
    /// A failed official-classification lookup: one quiet notice with Retry, so "no label shown" never has to be
    /// read as "no label exists". Mirrors the studio lane's notice and focus handling.
    @ViewBuilder var maturitySection: some View {
        if let model, model.maturityLookupFailed {
            HStack(spacing: 16) {
                Label(String(localized: "Official ratings couldn’t load."),
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
                if model.maturityLookupBusy { ProgressView().accessibilityLabel("Trying again…") }
                Button("Retry") {
                    Task {
                        await model.retryMaturity()
                        guard studioFocus == .maturityRetry, self.model === model else { return }
                        await Task.yield()
                        if model.maturityLookupFailed {
                            studioFocus = .maturityRetry
                        } else {
                            // Success or quiet absence: land on a durable action before Retry vanishes.
                            heroFocus = .play
                        }
                    }
                }
                .focused($studioFocus, equals: .maturityRetry)
                .accessibilityIdentifier("detail_maturity_retry")
            }
            .frame(maxWidth: .infinity, alignment: .leading).focusSection()
            .accessibilityElement(children: .contain)
        }
    }
}
