import DenKit
import Foundation

/// One episode an episode store counts as seen. `at` is nil for a bare watched flag with no time.
public struct SeenEpisode: Sendable {
    public let series: MediaIdentifier
    public let coord: EpisodeCoord
    public let at: Date?

    public init(series: MediaIdentifier, coord: EpisodeCoord, at: Date?) {
        self.series = series
        self.coord = coord
        self.at = at
    }
}

/// Watched history, one entry per series, newest first, built in one go from everything seen: the one-shot form of
/// `WatchedIndex`, for a caller with no index of its own to keep.
public enum EpisodeHistoryBuilder {
    /// - Parameters:
    ///   - seen: every seen episode, in any order; one coordinate seen more than once keeps its latest time.
    ///   - library: the title records. A series watched as a whole counts even with no episode seen, and is dated by
    ///     the later of its first watch and its status, as on the web.
    ///   - display: the series as shown; nil leaves it out, as an unnamed title waits on the web.
    ///   - layout: the series' seasons and last aired episode, for "x of y"; nil gives the seen count alone.
    public static func entries(
        seen: some Sequence<SeenEpisode>,
        library: [LibraryRecord],
        display: (MediaIdentifier) -> MediaItem?,
        layout: (MediaIdentifier) -> (seasons: [Season], lastAired: EpisodeCoord?)?
    ) -> [EpisodeHistoryEntry] {
        var index = WatchedIndex(seen: seen)
        return index.entries(library: library, display: display, layout: { id in
            layout(id).map { WatchedIndex.Layout(seasons: $0.seasons, lastAired: $0.lastAired) }
        })
    }
}
