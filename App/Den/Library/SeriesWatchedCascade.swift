import DenKit
import Foundation

/// The "mark a series watched" cascade (AUD-02): the library's own watched flag is not authoritative for a
/// series — Continue Watching, the episode list and the trackers all read the episode store instead — so
/// every entry point that can set the flag must also cascade through every aired episode, or a series reads
/// "watched" with nothing actually marked played. The Detail page's Seen button and every entry point
/// outside Detail (the Watchlist card menu, poster context menus) share this one path instead of each
/// flipping `LibraryModel`'s flag on its own.
@MainActor
enum SeriesWatchedCascade {
    /// Cascade a season — or the whole series when `season` is nil — to `watched`: the episodes, then the library's
    /// own watched flag as the shared store's completeness rule decides it (`cascadeTitleWatched`, the iPhone's
    /// own): the last unwatched season completes the series, any unwatch clears it. An unwatch of the whole series
    /// is the series' reset, a season's clears only that season.
    /// `asOf` makes the change as of that time rather than now (an assistant's request, den-spec assistant-v1 §6).
    @discardableResult
    static func set(_ detail: MediaDetail, watched: Bool, season: Int? = nil, asOf: Date? = nil,
                    library: LibraryModel, episodes: EpisodeProgressStore,
                    whilePresenting presentation: LibraryModel.PresentationLease? = nil,
                    canCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let episodeCoords = episodes.cascadeCoords(detail, season: season)
        guard !episodeCoords.isEmpty else { return true }
        guard let snapshot = episodes.mutationSnapshot(series: detail.identifier, coords: episodeCoords) else {
            return false
        }
        guard canCommit() else { return false }
        guard let events = writeEpisodes(detail, watched: watched, season: season, asOf: asOf,
                                         episodes: episodes) else { return false }
        let receipt = episodes.mutationReceipt(since: snapshot, newEvents: events)
        let titleWatched = episodes.cascadeTitleWatched(detail, watched: watched)
        if titleWatched != library.isWatched(detail.identifier) {
            let titleAccepted = await library.setWatched(
                detail.asItem, watched: titleWatched, at: asOf,
                whilePresenting: presentation, canCommit: canCommit
            )
            guard titleAccepted else {
                _ = episodes.restore(receipt)
                return false
            }
        }
        if watched { episodes.deliverEpisodeMutation(events) } else { episodes.deliverEpisodeReset(events) }
        return true
    }

    /// The episode half of `set`: a watched mark withholds its tracker events for the caller to deliver; an unwatch
    /// of a season clears that season, of the whole series resets it. Nil when the store refused.
    private static func writeEpisodes(_ detail: MediaDetail, watched: Bool, season: Int?, asOf: Date?,
                                      episodes: EpisodeProgressStore) -> [TrackerEvent]? {
        if watched {
            return episodes.markEpisodesWithheld(series: detail.identifier,
                                                 coords: episodes.cascadeCoords(detail, season: season),
                                                 watched: true, seriesItem: detail.asItem, asOf: asOf)
        }
        if let season {
            return episodes.unwatchSeasonWithheld(series: detail.identifier, season: season, asOf: asOf)
        }
        return episodes.clearWithheld(series: detail.identifier, asOf: asOf)
    }

    /// Mark a title watched for an entry point outside Detail that only has an id (the Watchlist card
    /// menu, poster context menus): a film flips the library flag directly; a series first resolves its
    /// season layout — the same lookup `EpisodeProgressStore.refreshSeriesShapes` uses for a series nobody
    /// has opened — then cascades through every aired episode via `set`, so it can never read watched with
    /// no episode marked. A series whose layout cannot be resolved changes nothing and returns false.
    @discardableResult
    static func markWatched(_ id: MediaIdentifier, asOf: Date? = nil,
                            library: LibraryModel, episodes: EpisodeProgressStore,
                            whilePresenting presentation: LibraryModel.PresentationLease? = nil,
                            canCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard canCommit() else { return false }
        guard id.mediaType == .tv else {
            return await library.markWatched(
                id, at: asOf, whilePresenting: presentation, canCommit: canCommit
            )
        }
        guard let resolveShape = episodes.resolveShape, let detail = await resolveShape(id) else {
            // No season layout available (offline, or TMDB can't name it). Writing only the title flag would
            // read watched with no episode marked and report success for a mutation that did not happen, so
            // nothing is written and the caller reports the failure (the Watchlist's Retry re-runs this).
            return false
        }
        guard canCommit() else { return false }
        return await set(detail, watched: true, asOf: asOf, library: library, episodes: episodes,
                         whilePresenting: presentation, canCommit: canCommit)
    }

    /// Clear a series from the Watchlist's Watched grid without leaving an episode-only half mutation when the
    /// title store refuses. Delivery is likewise withheld until both stores hold the requested state.
    @discardableResult
    static func markUnwatched(_ item: MediaItem, library: LibraryModel, episodes: EpisodeProgressStore,
                              whilePresenting presentation: LibraryModel.PresentationLease? = nil,
                              canCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard canCommit() else { return false }
        guard let snapshot = episodes.mutationSnapshot(series: item.identifier),
              let events = episodes.clearWithheld(series: item.identifier) else { return false }
        let receipt = episodes.mutationReceipt(since: snapshot)
        let titleAccepted = await library.setWatched(
            item, watched: false, whilePresenting: presentation, canCommit: canCommit
        )
        guard titleAccepted else {
            _ = episodes.restore(receipt)
            return false
        }
        episodes.deliverEpisodeReset(events)
        return true
    }
}
