import DenKit
import SwiftUI

extension DetailView {
    @ViewBuilder var studioSection: some View {
        maturitySection
        if let model, model.studioLookupFailed {
            HStack(spacing: 16) {
                Label(String(localized: "Some title details couldn’t load."),
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.secondary)
                if model.studioLookupBusy { ProgressView().accessibilityLabel("Trying again…") }
                Button("Retry") {
                    let hadStudios = !model.studios.isEmpty
                    studioRecoveryOwnsFocus = studioFocus == .retry
                    Task {
                        await model.retryStudios()
                        guard studioRecoveryOwnsFocus, self.model === model else { return }
                        if model.studioLookupFailed {
                            studioRecoveryOwnsFocus = false
                            await Task.yield()
                            studioFocus = .retry
                        } else if model.studios.isEmpty {
                            studioRecoveryOwnsFocus = false
                            await Task.yield()
                            // A successful empty answer is quiet; land on a durable action before Retry vanishes.
                            heroFocus = .play
                        } else if hadStudios, let first = model.studios.first {
                            // Already-mounted studio buttons won't fire `onAppear` again on `.firstPage` recovery.
                            studioRecoveryOwnsFocus = false
                            await Task.yield()
                            studioFocus = .studio(first.id)
                        }
                    }
                }
                .focused($studioFocus, equals: .retry)
                .onMoveCommand { _ in
                    studioRecoveryOwnsFocus = false
                }
                .accessibilityIdentifier("detail_studio_retry")
            }
            .frame(maxWidth: .infinity, alignment: .leading).focusSection()
            .accessibilityElement(children: .contain)
        }
        if let studios = model?.studios, !studios.isEmpty {
            HStack(spacing: 16) {
                ForEach(studios) { studio in
                    Button { router.push(StudioRoute(studio: studio)) } label: {
                        Label(studio.name, systemImage: "building.2")
                    }
                    .focused($studioFocus, equals: .studio(studio.id))
                    // The successful lookup replaces Retry with this button. Ask for focus only once the
                    // replacement is mounted; assigning its FocusState before `onAppear` can fall back to Play.
                    .onAppear {
                        guard studioRecoveryOwnsFocus, studio.id == model?.studios.first?.id else { return }
                        studioRecoveryOwnsFocus = false
                        studioFocus = .studio(studio.id)
                    }
                    .accessibilityIdentifier("detail_studio_\(studio.id)")
                    .accessibilityHint("Shows every title from \(studio.name)")
                }
            }
            .buttonStyle(.bordered).font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading).focusSection()
        }
    }
}
