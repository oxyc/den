import Foundation

/// Routes recommendation requests to the **highest available tier** (AI → TMDB),
/// degrading gracefully. Add tiers as they ship;
/// the pipeline picks the best one that reports `isAvailable()`.
public struct RecoPipeline: Sendable {
    private let providers: [any RecoProvider]
    /// Whether the active profile may be recommended titles by these tiers. Every tier is a TMDB or tracker list
    /// with no maturity evidence, so a restricted profile (`false`) gets nothing from them rather than a
    /// post-filtered remainder.
    private let isPermitted: @Sendable () -> Bool

    /// Providers in any order; the pipeline sorts by tier internally.
    public init(_ providers: [any RecoProvider], isPermitted: @escaping @Sendable () -> Bool = { true }) {
        self.providers = providers.sorted { $0.tier > $1.tier }
        self.isPermitted = isPermitted
    }

    /// The first (highest) available tier, or nil if none are available.
    public func activeProvider() async -> (any RecoProvider)? {
        for provider in providers where await provider.isAvailable() {
            return provider
        }
        return nil
    }

    /// "More like this" for one title, from the best tier that can actually answer *for that title*.
    public func recommendations(
        for seed: MediaIdentifier,
        excluding: Set<MediaIdentifier> = [],
        limit: Int = 20
    ) async throws -> [MediaItem] {
        await firstAnswer(from: providers.filter(\.servesSeeds)) { provider in
            try await provider.recommendations(for: seed, excluding: excluding, limit: limit)
        }
    }

    /// The first tier with something to say. A tier that is switched off, fails, or has nothing to add hands
    /// the question down instead of ending it — serving only the single highest available tier meant that a
    /// tier reporting itself available and then answering 403 emptied every personalized row on Home, and
    /// took the billboard with them.
    private func firstAnswer(
        from candidates: [any RecoProvider],
        _ ask: (any RecoProvider) async throws -> [MediaItem]
    ) async -> [MediaItem] {
        guard isPermitted() else {
            DenLog.shared.notice(.reco, "recommendations withheld: the active profile is restricted")
            return []
        }
        for provider in candidates {
            guard await provider.isAvailable() else { continue }
            do {
                let items = try await ask(provider)
                if !items.isEmpty { return items }
            } catch {
                // Cancelled: the row that asked is gone, so no other tier is asked on its behalf.
                if Task.isCancelled { return [] }
                DenLog.shared.warning(.reco, "\(provider.tier) tier failed (\(DenLog.errorClass(error))) — asking the next")
            }
        }
        return []
    }

    /// "You might also like" aggregated from several seeds (watchlist/history),
    /// deduped and excluding everything already seen (the Home row): TMDB recs from
    /// local seeds.
    public func youMightAlsoLike(
        seeds: [MediaIdentifier],
        excluding: Set<MediaIdentifier> = [],
        limit: Int = 20,
        maxSeeds: Int = 8
    ) async throws -> [MediaItem] {
        guard !seeds.isEmpty else { return [] }
        // Bound to the most-recent K seeds (callers pass newest-first). Any tier may answer this one: an
        // account-level list is a fair aggregate even though it is no use for a single seed.
        let usedSeeds = Array(seeds.prefix(maxSeeds))
        let exclude = excluding.union(seeds)
        return await firstAnswer(from: providers) { provider in
            try await aggregate(from: provider, seeds: usedSeeds, excluding: exclude, limit: limit)
        }
    }

    /// One tier's answer across several seeds, fetched **concurrently** — the rows used to trickle in over N
    /// serial round-trips (AUD-08) — then merged in seed order and deduped, so the result doesn't depend on
    /// which request finished first.
    private func aggregate(
        from provider: any RecoProvider,
        seeds: [MediaIdentifier],
        excluding exclude: Set<MediaIdentifier>,
        limit: Int
    ) async throws -> [MediaItem] {
        let perSeed = try await withThrowingTaskGroup(of: (Int, [MediaItem]).self) { group in
            for (index, seed) in seeds.enumerated() {
                group.addTask {
                    if Task.isCancelled { return (index, []) }
                    return (index, try await provider.recommendations(for: seed, excluding: exclude, limit: limit))
                }
            }
            var collected = Array(repeating: [MediaItem](), count: seeds.count)
            for try await (index, recs) in group { collected[index] = recs }
            return collected
        }
        var seen = exclude
        var result: [MediaItem] = []
        for recs in perSeed {
            for item in recs where seen.insert(item.identifier).inserted {
                result.append(item)
                if result.count == limit { return result }
            }
        }
        return result
    }
}
