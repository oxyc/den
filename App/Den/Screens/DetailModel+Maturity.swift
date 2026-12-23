import DenKit
import Foundation

extension DetailModel {
    /// The title's official classifications: published labels first, then a live provider's observations
    /// (`MaturityProvenance`). A failure is typed and recoverable; it never reads as "no ratings".
    func loadMaturityRatings() async {
        guard !maturityLookupBusy, let atlas = index().atlas else { return }
        let generation = maturityGeneration
        maturityLookupBusy = true
        defer { if generation == maturityGeneration { maturityLookupBusy = false } }
        let presented: [AtlasMaturityRating]
        do {
            switch try await atlas.maturityLookup(for: id) {
            case .unsupported: presented = []
            case .available(let answer): presented = MaturityProvenance.presented(answer)
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == maturityGeneration, index().atlas === atlas else { return }
            maturityLookupFailed = true
            DenLog.shared.warning(.addon, "atlas maturity for \(id) failed: \(error)")
            return
        }
        guard generation == maturityGeneration, index().atlas === atlas else { return }
        maturityRatings = presented
        maturityLookupFailed = false
    }

    /// Retry the failed lookup only. Duplicate activations coalesce through `maturityLookupBusy`.
    func retryMaturity() async {
        guard maturityLookupFailed, !maturityLookupBusy else { return }
        await loadMaturityRatings()
    }

    func retireMaturityRecovery() {
        maturityGeneration &+= 1
        maturityLookupBusy = false
    }
}
