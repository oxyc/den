import DenKit
import Foundation

extension SearchModel {
    /// The search's snapshots. A restricted profile's search is DenKit's `eligibleStream(_:approved:query:)` over its
    /// exact-approved titles already in hand, as on the iPhone: atlas missing or failing still lists the approved
    /// titles that match, and fails only when none do.
    func searchSnapshots(_ query: String) -> AsyncThrowingStream<SearchSnapshot, Error> {
        guard discovery.restrictsToEligible else { return discovery.searchSnapshots(query) }
        let eligible = TitleSearchEngine.eligibleStream(
            discovery.eligibleSearchStream(query), approved: approvedCandidates(), query: query
        )
        return AsyncThrowingStream { continuation in
            let relay = Task {
                do {
                    for try await batch in eligible { continuation.yield(SearchSnapshot(items: batch, settled: true)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }

    /// Records where a snapshot's titles came from. The profile's own approved matches that the shared stream added
    /// count as personal, so revoking one retires its card without restarting the search.
    func noteRemoteResults(_ remote: [SearchItem], query: String) {
        let ids = Set(remote.compactMap(\.mediaIdentifier))
        guard discovery.restrictsToEligible else { remoteResultIDs = ids; return }
        let own = Set(TitleSearchEngine.withApprovedMatches([], approved: approvedCandidates(), query: query)
            .compactMap(\.mediaIdentifier))
        remoteResultIDs = ids.subtracting(own)
        personalResultIDs.formUnion(ids.intersection(own))
    }

    /// The exact-approved titles whose display is already in hand: the library's, then those resolved earlier.
    private func approvedCandidates() -> [MediaItem] {
        let approvedIDs = approvedTitleIDs()
        return library.searchableItems.filter { approvedIDs.contains($0.identifier) }
            + approvedItems.values.filter { approvedIDs.contains($0.identifier) }
    }
}
