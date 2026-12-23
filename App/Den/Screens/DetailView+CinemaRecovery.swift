import DenKit
import SwiftUI

extension DetailView {
    func cinemaRecoveryAlert<Content: View>(_ content: Content, bundle: DetailBundle) -> some View {
        content.alert("Only cinema recordings so far",
                      isPresented: Binding(get: { cinemaRecovery != nil },
                                           set: { if !$0 { cinemaRecovery = nil } })) {
            Button("Cancel", role: .cancel) { cinemaRecovery = nil }
            Button("Play anyway") {
                let recovery = cinemaRecovery
                cinemaRecovery = nil
                Task { await recoverCinemaPlayback(recovery, bundle: bundle) }
            }
        } message: {
            Text("Camera and telesync copies have poor picture and sound. "
                 + "You can wait for a proper release or play the best one now.")
        }
    }

    private func recoverCinemaPlayback(_ recovery: CinemaRecovery?, bundle: DetailBundle) async {
        let detail = bundle.detail
        guard let decision = currentPolicyDecision(for: detail), decision.allows else { return }
        switch recovery {
        case .movie?:
            await playPrimary(bundle, trailerOnly: false, decision: decision, allowCinemaRecordings: true)
        case .seriesNext?:
            await playSeriesNext(bundle, decision: decision, allowCinemaRecordings: true)
        case .episode(let target)?:
            await playEpisode(detail, target, decision: decision, allowCinemaRecordings: true)
        case nil:
            break
        }
    }

    /// Whether Play will start with a wait, said before the press rather than after it. Read from the list Play
    /// targets (a series' next episode has its own), by the shared rule (`SourceAvailability.playButton`).
    @ViewBuilder
    func readinessNote(_ detail: MediaDetail) -> some View {
        if cinemaOnly {
            Text("Only cinema recordings so far (camera or telesync) — poor picture and sound.")
                .font(.callout).foregroundStyle(.secondary)
                .accessibilityIdentifier("detail_only_cinema_recordings")
        } else if playButtonState(detail) == .needsPreparing {
            Group {
                if let tier = preparationTier(detail) {
                    Text(verbatim: tier.preparationNote(locale: locale))
                } else {
                    Text("Needs preparing — may take a while")
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .accessibilityIdentifier("detail_all_uncached")
        }
    }
}
