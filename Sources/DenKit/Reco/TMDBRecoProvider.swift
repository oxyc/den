import Foundation

/// The baseline reco tier (always available): TMDB `/recommendations` merged with
/// `/similar`, deduped, excluding already-seen titles.
/// Recommendations are favoured over similar (TMDB's recommendations are
/// behaviour-based and generally stronger); within each, original order is kept.
public struct TMDBRecoProvider: RecoProvider {
    public let tier: RecoTier = .tmdb
    private let source: any RelatedTitlesSource

    public init(source: any RelatedTitlesSource) {
        self.source = source
    }

    public func isAvailable() async -> Bool { true }

    public func recommendations(
        for seed: MediaIdentifier,
        excluding: Set<MediaIdentifier> = [],
        limit: Int = 20
    ) async throws -> [MediaItem] {
        async let recommended = source.recommendations(seed, page: 1)
        async let similar = source.similar(seed, page: 1)
        let merged = try await recommended.items + similar.items

        var seen = excluding
        seen.insert(seed)   // never recommend the seed back
        var result: [MediaItem] = []
        for item in merged where seen.insert(item.identifier).inserted {
            result.append(item)
            if result.count == limit { break }
        }
        return result
    }
}
