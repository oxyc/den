import DenKit
import DenLibraryClient
import Foundation

extension MobileAppState {
    /// The canonical Apple search engine's progressive snapshots. Atlas is wired into this same engine, so a
    /// later answer enriches/reorders one owned search instead of replacing a fast TMDB set with sparse cards.
    func searchSnapshots(
        _ query: String, scope: TitleSearchScope, access: TitleSearchService.Access,
        includesPreliminaryTitles _: Bool
    ) -> AsyncThrowingStream<[SearchItem], Error> {
        AsyncThrowingStream { continuation in
            let relay = Task {
                do {
                    if case .syncedLibraryOnly = access {
                        let items = try await TitleSearchService(client: discoveryClient)
                            .searchItems(query, scope: scope, access: access, atlas: nil)
                        continuation.yield(visibleSearchItems(items))
                        continuation.finish()
                        return
                    }
                    let restricted = discoveryAccess == .eligibleOnly
                    let approved = restricted ? library?.searchableItems ?? [] : []
                    let engine = await searchEngine(access: access)
                    var last: [SearchItem] = []
                    @MainActor func publish(_ items: [SearchItem]) throws {
                        try Task.checkCancellation()
                        let snapshot = visibleSearchItems(Self.scoped(items, to: scope))
                        if snapshot != last {
                            last = snapshot
                            continuation.yield(snapshot)
                        }
                    }
                    if restricted {
                        // Atlas alone, as on the TV, and past the fused cache another profile's search filled; the
                        // profile's own titles follow, and stay when atlas is missing or fails.
                        for try await batch in engine.eligibleStream(query, approved: approved) {
                            try publish(batch)
                        }
                    } else {
                        for try await answer in engine.snapshots(query) { try publish(answer.items) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }

    private nonisolated static func scoped(_ items: [SearchItem], to scope: TitleSearchScope) -> [SearchItem] {
        var seen = Set<String>()
        return items.filter { item in
            let included = switch item {
            case .person: scope == .all
            case .media(let media): scope == .all
                || (scope == .movies && media.mediaType == .movie)
                || (scope == .series && media.mediaType == .tv)
            }
            return included && seen.insert(item.id).inserted
        }
    }
}
