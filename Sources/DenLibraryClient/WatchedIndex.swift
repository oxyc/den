import DenKit
import Foundation

/// What each series has seen, kept up to date one series at a time, and the Watched history read from it.
///
/// The TV's and the iPhone/iPad's episode stores each keep one: a change replaces only the series it touched, and a
/// series' "x of y" is worked out once per seen set and season layout, not on every read. Rebuilding the history
/// from every seen episode on each read held the TV's Watchlist for 384 ms at 500 series and 8,000 episodes, and did
/// it again under the player on every progress save.
public struct WatchedIndex: Sendable {
    /// A series' seasons and last aired episode, for "x of y".
    public struct Layout: Equatable, Sendable {
        public let seasons: [Season]
        public let lastAired: EpisodeCoord?

        public init(seasons: [Season], lastAired: EpisodeCoord?) {
            self.seasons = seasons
            self.lastAired = lastAired
        }
    }

    private var seen: [MediaIdentifier: [EpisodeCoord: Date?]] = [:]
    /// Each series' tally beside the layout it was counted against; dropped when the series' seen set changes.
    private var tallies: [MediaIdentifier: (layout: Layout?, tally: EpisodeHistoryTally)] = [:]

    public init() {}

    /// Every seen episode, in any order; one coordinate seen more than once keeps its latest time.
    public init(seen episodes: some Sequence<SeenEpisode>) {
        for episode in episodes {
            seen[episode.series, default: [:]].noteSeen(episode.coord, at: episode.at)
        }
    }

    /// Replace what one series has seen (empty forgets it). Returns whether anything changed.
    @discardableResult
    public mutating func replace(_ id: MediaIdentifier, seen episodes: [EpisodeCoord: Date?]) -> Bool {
        let next = episodes.isEmpty ? nil : episodes
        guard seen[id] != next else { return false }
        seen[id] = next
        tallies[id] = nil
        return true
    }

    /// Watched history, one entry per series, newest first, as Den Web's `watchedHistory` builds it.
    /// - Parameters:
    ///   - library: the title records. A series watched as a whole counts even with no episode seen, and is dated by
    ///     the later of its first watch and its status, as on the web.
    ///   - display: the series as shown; nil leaves it out, as an unnamed title waits on the web.
    ///   - layout: the series' seasons and last aired episode, for "x of y"; nil gives the seen count alone.
    public mutating func entries(
        library: [LibraryRecord],
        display: (MediaIdentifier) -> MediaItem?,
        layout: (MediaIdentifier) -> Layout?
    ) -> [EpisodeHistoryEntry] {
        let records = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let watchedTitles = library.filter { $0.id.mediaType == .tv && $0.status.value == .watched }.map(\.id)
        let ids = Set(seen.keys).union(watchedTitles)
        var entries: [EpisodeHistoryEntry] = []
        entries.reserveCapacity(ids.count)
        for id in ids {
            let watched = seen[id] ?? [:]
            let episodeDate = watched.values.compactMap { $0 }.max()
            let titleDate = records[id].flatMap { record -> Date? in
                guard record.status.value == .watched else { return nil }
                return Self.later(record.watchedAt, record.status.at)
            }
            guard let watchedAt = Self.later(episodeDate, titleDate), let series = display(id) else { continue }
            let tally = tally(id, watched: watched, layout: layout(id))
            entries.append(EpisodeHistoryEntry(series: series, watchedEpisodes: tally.watchedEpisodes,
                                               totalEpisodes: tally.totalEpisodes, latestEpisode: tally.latestEpisode,
                                               watchedAt: watchedAt))
        }
        return entries.sorted { lhs, rhs in
            lhs.watchedAt != rhs.watchedAt ? lhs.watchedAt > rhs.watchedAt : Self.order(lhs.id, rhs.id)
        }
    }

    private mutating func tally(_ id: MediaIdentifier, watched: [EpisodeCoord: Date?],
                                layout: Layout?) -> EpisodeHistoryTally {
        if let known = tallies[id], known.layout == layout { return known.tally }
        let tally = EpisodeHistoryProjection.tally(watched: watched.keys, seasons: layout?.seasons,
                                                   lastAired: layout?.lastAired)
        tallies[id] = (layout, tally)
        return tally
    }

    static func later(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (lhs?, rhs?): max(lhs, rhs)
        case (let date?, nil), (nil, let date?): date
        case (nil, nil): nil
        }
    }

    private static func order(_ lhs: MediaIdentifier, _ rhs: MediaIdentifier) -> Bool {
        lhs.mediaType.rawValue != rhs.mediaType.rawValue
            ? lhs.mediaType.rawValue < rhs.mediaType.rawValue : lhs.id.rawValue < rhs.id.rawValue
    }
}

extension [EpisodeCoord: Date?] {
    /// Note one seen episode: a coordinate seen more than once keeps its latest time, and a time beats none.
    public mutating func noteSeen(_ coord: EpisodeCoord, at: Date?) {
        self[coord] = WatchedIndex.later(self[coord].flatMap { $0 }, at)
    }
}
