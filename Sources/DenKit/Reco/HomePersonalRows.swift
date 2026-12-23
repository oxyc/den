import Foundation

/// Home's rows seeded by the household's own library — "Because you watched X", "Because you added X to your
/// Watchlist" and "You Might Also Like" — as the TV and the phone both build them. Atlas answers each; TMDB's
/// recommendations (`RecoPipeline`) stand in only when atlas cannot be reached, never for an empty atlas answer.
public enum HomePersonalRows {
    /// Titles per row, as on Den Web and the TV.
    public static let rowLimit = 20

    public enum Reason: Sendable, Equatable { case watched, watchlisted }

    /// A library title a row is built around.
    public struct Seed: Sendable, Equatable {
        public let id: MediaIdentifier
        public let title: String
        public let reason: Reason

        public init(id: MediaIdentifier, title: String, reason: Reason) {
            self.id = id
            self.title = title
            self.reason = reason
        }
    }

    /// The library's titles, most recent first: the latest of watched, reacted to and added.
    public static func byRecency(_ records: [LibraryRecord]) -> [LibraryRecord] {
        // Each record's recency once, not twice per comparison.
        records.map { (max($0.watchedAt ?? .distantPast, $0.reaction.at, $0.addedAt), $0) }
            .sorted { $0.0 > $1.0 }
            .map(\.1)
    }

    /// The seeds, from records already in `byRecency` order: the `perReason` most recent watched or liked titles,
    /// then the `perReason` most recent watchlisted ones. A title with no name cannot head a row and is skipped.
    public static func seeds(_ newestFirst: [LibraryRecord], perReason: Int = 2) -> [Seed] {
        let named = newestFirst.lazy.filter { !$0.title.isEmpty }
        let watched = named.filter {
            $0.status.value == .watched || $0.reaction.value == .love || $0.reaction.value == .like
        }.prefix(perReason).map { Seed(id: $0.id, title: $0.title, reason: .watched) }
        let listed = named.filter { $0.status.value == .watchlist }
            .prefix(perReason).map { Seed(id: $0.id, title: $0.title, reason: .watchlisted) }
        return Array(watched) + Array(listed)
    }

    /// One row per seed, in seed order, each without the library's titles or any title an earlier row shows. A seed
    /// with nothing left to show has no row. Row ids are Den Web's (`byw-movie-603`, `wl-tv-1399`).
    public static func seedRows(_ seeds: [Seed], library: Set<MediaIdentifier>, atlas: AtlasIndex?,
                                fallback: RecoPipeline) async -> [DiscoveryShelf] {
        let answers = await withTaskGroup(of: (Int, [MediaItem]).self) { group in
            for (offset, seed) in seeds.enumerated() {
                group.addTask {
                    (offset, await suggestions(for: seed.id, library: library, atlas: atlas, fallback: fallback))
                }
            }
            var byOffset: [Int: [MediaItem]] = [:]
            for await (offset, items) in group { byOffset[offset] = items }
            return byOffset
        }
        var used = library
        return seeds.enumerated().compactMap { offset, seed in
            let fresh = (answers[offset] ?? []).filter { used.insert($0.identifier).inserted }
            guard !fresh.isEmpty else { return nil }
            let key = "\(seed.id.mediaType.rawValue)-\(seed.id.id.rawValue)"
            return switch seed.reason {
            case .watched: DiscoveryShelf(id: "byw-\(key)", heading: .becauseWatched(seed.title), items: fresh)
            case .watchlisted: DiscoveryShelf(id: "wl-\(key)", heading: .becauseWatchlisted(seed.title), items: fresh)
            }
        }
    }

    private static func suggestions(for seed: MediaIdentifier, library: Set<MediaIdentifier>, atlas: AtlasIndex?,
                                    fallback: RecoPipeline) async -> [MediaItem] {
        if let atlas {
            do {
                return try await atlas.suggestions(for: seed, limit: rowLimit).titles
                    .filter { !library.contains($0.identifier) }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return [] }
                DenLog.shared.warning(.addon, "home seed row: atlas failed (\(DenLog.errorClass(error))) — using reco")
            }
        }
        do {
            return try await fallback.recommendations(for: seed, excluding: library, limit: rowLimit)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return [] }
            DenLog.shared.warning(.reco, "home seed row fallback failed: \(DenLog.errorClass(error))")
            return []
        }
    }

    /// Atlas's fan picks pooled over the library (most recent first), named by `hydrate`; the recommendation
    /// pipeline answers only when atlas is absent or unreachable.
    public static func youMightAlsoLike(library: [MediaIdentifier], atlas: AtlasIndex?,
                                        hydrate: @Sendable ([MediaIdentifier]) async -> [MediaItem],
                                        fallback: RecoPipeline) async -> [MediaItem] {
        guard !library.isEmpty, !Task.isCancelled else { return [] }
        if let atlas {
            do {
                let usedSeeds = Array(library.prefix(AddonClient.maxSuggestionSeeds))
                let excluded = Set(library.prefix(AddonClient.maxSuggestionTitles))
                let owned = Set(library)
                // Atlas caps `exclude` at 500. Ask far enough past that cap to keep a full row for larger libraries,
                // and drop library ids before hydration so they never turn into wasted TMDB calls.
                let limit = min(AddonClient.maxSuggestionTitles, rowLimit + max(0, owned.count - excluded.count))
                let ids = try await atlas.pooledSuggestions(seeds: usedSeeds, excluding: excluded, limit: limit)
                    .filter { !owned.contains($0) }
                guard !ids.isEmpty else { return [] }
                return await hydrate(Array(ids.prefix(rowLimit)))
            } catch is CancellationError {
                return []
            } catch {
                guard !Task.isCancelled else { return [] }
                DenLog.shared.warning(.addon, "home you might also like: atlas failed (\(DenLog.errorClass(error))) — using reco")
            }
        }
        guard !Task.isCancelled else { return [] }
        do {
            return try await fallback.youMightAlsoLike(seeds: library, excluding: Set(library), limit: rowLimit)
        } catch {
            DenLog.shared.warning(.reco, "home you might also like fallback failed: \(DenLog.errorClass(error))")
            return []
        }
    }
}
