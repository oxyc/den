import DenKit
import Foundation

/// The quiet toast for a request that was applied, shown by the companion inbox's confirmation.
enum AssistantNotice {
    static func text(for applied: AssistantDrainer.Applied) -> String {
        let who = applied.client ?? "Your assistant"
        let title = applied.title.map { "“\($0)”" } ?? "a title"
        if let refusal = applied.refusal { return "\(who) asked to play \(title), but \(refusal)" }
        switch applied.action {
        case .play: return "\(who) is playing \(title)"
        case .playTrailer: return "\(who) is playing the trailer for \(title)"
        case .watchlistAdd: return "\(who) added \(title) to your watchlist"
        case .watchlistRemove: return "\(who) removed \(title) from your watchlist"
        case .seen(_, let value, let season, let episode):
            let what = episode != nil ? "an episode of \(title)" : season != nil ? "a season of \(title)" : title
            return "\(who) marked \(what) \(value ? "seen" : "unseen")"
        case .rate(_, let reaction):
            return reaction == nil ? "\(who) cleared your rating of \(title)" : "\(who) rated \(title)"
        }
    }
}

/// An accepted assistant request, performed exactly as the person's own tap on that title is (den-spec
/// wire/assistant-v1.md §6): the same `LibraryModel` and `EpisodeProgressStore` entry points the Detail page, the
/// Watchlist menu and the episode list call, so the library write, tracker delivery and the removals latch apply to it
/// unchanged and no other path exists for it. The change is made as of the request's time, so it never overrides one
/// made after the request was sent.
@MainActor
struct AssistantTapPath: AssistantEffects {
    let library: LibraryModel
    let episodes: EpisodeProgressStore
    let isCurrent: @MainActor () -> Bool

    init(library: LibraryModel, episodes: EpisodeProgressStore,
         isCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.library = library
        self.episodes = episodes
        self.isCurrent = isCurrent
    }

    // swiftlint:disable:next cyclomatic_complexity
    func perform(_ action: AssistantAction, at: Date) async -> AssistantPerformed? {
        guard canCommit() else { return nil }
        let id = MediaIdentifier(action.title.id, action.title.type)
        // The Watchlist card and a reaction need a title and poster, which a request does not carry; the other ops
        // resolve one only to name the title in the notice.
        let item = await library.resolveDisplay?(id)
        guard canCommit() else { return nil }
        switch action {
        case .watchlistAdd:
            guard let item else { return nil }
            guard await library.addToWatchlist(item, at: at, canCommit: canCommit) else { return nil }
        case .watchlistRemove:
            guard await library.remove(id, at: at, canCommit: canCommit) else { return nil }
        case .seen(_, let value, let season, let episode):
            guard await setSeen(id, item: item, value: value, season: season, episode: episode, at: at) else { return nil }
        case .rate(_, let reaction):
            guard let item else { return nil }
            guard await library.react(item, reaction, at: at, canCommit: canCommit) else { return nil }
        case .play, .playTrailer:
            return nil   // the TV queue's (§16): `AssistantPlayPath` plays them; den-core refuses them here as wrong_queue
        }
        return AssistantPerformed(title: item?.title)
    }

    private func canCommit() -> Bool { isCurrent() && !Task.isCancelled }

    /// Seen or unseen on a film, a series, a season or an episode. A mark that is already as asked changes nothing.
    private func setSeen(_ id: MediaIdentifier, // swiftlint:disable:this function_parameter_count
                         item: MediaItem?, value: Bool, season: Int?, episode: Int?,
                         at: Date) async -> Bool {
        if let season, let episode {
            guard canCommit() else { return false }
            return episodes.markEpisode(series: id, season: season, episode: episode, watched: value,
                                        seriesItem: item, asOf: at)
        }
        guard id.mediaType == .tv else {
            if value {
                return await SeriesWatchedCascade.markWatched(id, asOf: at, library: library, episodes: episodes,
                                                              canCommit: canCommit)
            } else {
                return await library.markUnwatched(id, at: at, canCommit: canCommit)
            }
        }
        // No season layout (offline, or TMDB can't name it): a flag-only write would leave the episodes
        // disagreeing, so neither Seen nor Unseen is applied and the request fails.
        guard let detail = await episodes.resolveShape?(id) else { return false }
        let coords = episodes.cascadeCoords(detail, season: season)
        let marked = coords.allSatisfy { episodes.isWatched(series: id, season: $0.season, episode: $0.episode) == value }
        if marked, season != nil || library.isWatched(id) == value { return true }
        guard canCommit() else { return false }
        return await SeriesWatchedCascade.set(detail, watched: value, season: season, asOf: at,
                                              library: library, episodes: episodes, canCommit: canCommit)
    }
}
