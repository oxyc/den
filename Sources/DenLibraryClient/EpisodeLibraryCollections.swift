import DenKit
import Foundation

/// A series poster's second line as counts, worded (and localized) where it is drawn: its regular seasons when it
/// has more than one, else the episodes of its one season. A series whose layout is not known has none ("Series").
public enum PosterSeriesSize: Sendable, Equatable {
    case seasons(Int)
    case episodes(Int)
}

/// The Continue Watching row: every title on it in order, as records, and its series' cards.
public struct EpisodeContinueRow: Sendable, Equatable {
    public let records: [LibraryRecord]
    public let entries: [EpisodeContinueEntry]

    /// A row of exactly these series, in this order: an already decided row, as a test or a filter holds one.
    public init(series entries: [EpisodeContinueEntry]) {
        self.entries = entries
        records = entries.map(Self.record)
    }

    private init(records: [LibraryRecord], entries: [EpisodeContinueEntry]) {
        self.records = records
        self.entries = entries
    }

    /// The row from every started series and the library's in-progress films, as `ContinueWatching.row` places and
    /// orders it — the rule the TV's row comes from too. A series is on it by its episode decision alone, never by its
    /// title record; a film by its record, unless dismissed since it last played.
    public static func assemble(_ candidates: [EpisodeContinueCandidate], titleContinueWatching: [LibraryRecord],
                                titleDismissals: [MediaIdentifier: Date]) -> Self {
        var films: [MediaIdentifier: LibraryRecord] = [:]
        var filmOrder: [ContinueWatching.RowFilm] = []
        for record in titleContinueWatching where record.id.mediaType == .movie && films[record.id] == nil {
            films[record.id] = record
            filmOrder.append(.init(id: record.id, progressAt: record.progress.at, dismissedAt: titleDismissals[record.id]))
        }
        let series = Dictionary(candidates.lazy.filter(\.row.mayBeOnRow).map { ($0.id, $0) },
                                uniquingKeysWith: { first, _ in first })
        let row = ContinueWatching.row(series: series.values.map(\.row), films: filmOrder)
        var records: [LibraryRecord] = []
        var entries: [EpisodeContinueEntry] = []
        for place in row {
            if let at = place.place, let candidate = series[place.id] {
                let entry = candidate.entry(at: at)
                entries.append(entry)
                records.append(Self.record(entry))
            } else if place.place == nil, let film = films[place.id] {
                records.append(film)
            }
        }
        return Self(records: records, entries: entries)
    }

    /// The row with only `ids`, in the order it keeps.
    public func restricted(to ids: Set<MediaIdentifier>) -> Self {
        Self(records: records.filter { ids.contains($0.id) }, entries: entries.filter { ids.contains($0.id) })
    }

    private static func record(_ entry: EpisodeContinueEntry) -> LibraryRecord {
        EpisodeLibraryCollections.projectedRecord(
            entry.series, status: .inProgress, progress: entry.target.resumeFraction,
            date: entry.updatedAt, timeSeconds: entry.seconds
        )
    }
}

/// One shared presentation of title-level and episode-level activity.
///
/// Episode history is more precise for a series, so it replaces a title-level watched row with the same typed id.
/// Continue Watching is `EpisodeContinueRow`, the policy's row, so Home and Library cannot disagree about it.
public struct EpisodeLibraryCollections: Sendable, Equatable {
    public let continueRow: EpisodeContinueRow
    public var continueWatching: [LibraryRecord] { continueRow.records }
    public let watched: [LibraryRecord]
    public var episodeContinue: [EpisodeContinueEntry] { continueRow.entries }
    public let episodeHistory: [EpisodeHistoryEntry]
    public let posterSeriesSizes: [MediaIdentifier: PosterSeriesSize]
    /// The series with an episode mark (`EpisodeLibraryModel.markedSeries`), which a poster shows as being watched.
    public let markedSeries: Set<MediaIdentifier>

    public init(
        continueRow: EpisodeContinueRow = EpisodeContinueRow(series: []),
        titleWatched: [LibraryRecord],
        episodeHistory: [EpisodeHistoryEntry],
        posterSeriesSizes: [MediaIdentifier: PosterSeriesSize] = [:],
        markedSeries: Set<MediaIdentifier> = []
    ) {
        self.continueRow = continueRow
        self.episodeHistory = episodeHistory
        self.posterSeriesSizes = posterSeriesSizes
        self.markedSeries = markedSeries
        watched = Self.merged(titleWatched, replacingWith: episodeHistory.map(Self.historyRecord))
    }

    @MainActor
    public static func load(library: LibraryModel, episodes: EpisodeLibraryModel) async -> Self {
        await load(
            titleWatchlist: library.watchlist,
            titleContinueWatching: library.continueWatching,
            titleWatched: library.watched,
            episodes: episodes
        )
    }

    /// Snapshot the observable library on its owner, then perform the aggregate on the cooperative executor. The
    /// episode actor owns its indexes; no part of the O(n) merge/sort needs the UI actor.
    public nonisolated static func load(
        titleWatchlist: [LibraryRecord],
        titleContinueWatching: [LibraryRecord],
        titleWatched: [LibraryRecord],
        episodes: EpisodeLibraryModel
    ) async -> Self {
        await loaded(titleWatchlist: titleWatchlist, titleContinueWatching: titleContinueWatching,
                     titleWatched: titleWatched, episodes: episodes).collections
    }

    /// `load`, with the Continue Watching candidates the row can place (`mayBeOnRow`), for a projection that keeps
    /// them and asks again only about the series a write changed.
    public nonisolated static func loaded(
        titleWatchlist: [LibraryRecord],
        titleContinueWatching: [LibraryRecord],
        titleWatched: [LibraryRecord],
        episodes: EpisodeLibraryModel
    ) async -> (collections: Self, candidates: [EpisodeContinueCandidate]) {
        var byID: [MediaIdentifier: LibraryRecord] = [:]
        for record in titleWatchlist + titleContinueWatching + titleWatched {
            byID[record.id] = record
        }
        async let next = episodes.continueCandidates(library: Array(byID.values))
        async let history = episodes.history(library: Array(byID.values))
        let (candidates, watched) = await (next, history)
        let row = EpisodeContinueRow.assemble(candidates, titleContinueWatching: titleContinueWatching,
                                              titleDismissals: await episodes.titleDismissals())
        let sizeIDs = Array(Set(byID.keys).union(row.entries.map(\.id)).union(watched.map(\.id)))
        let sizes = await episodes.posterSeriesSizes(for: sizeIDs)
        let collections = Self(
            continueRow: row,
            titleWatched: titleWatched,
            episodeHistory: watched,
            posterSeriesSizes: sizes,
            markedSeries: await episodes.markedSeries()
        )
        return (collections, candidates.filter(\.row.mayBeOnRow))
    }

    public func continueSubtitle(for id: MediaIdentifier) -> String? {
        episodeContinue.first(where: { $0.id == id }).map {
            "S\($0.target.episode.season) · E\($0.target.episode.episode)"
        }
    }

    /// The episode each Continue Watching series resumes at; absent while one waits for an episode not out yet.
    public var resumeEpisodes: [MediaIdentifier: EpisodeCoord] {
        Dictionary(episodeContinue.filter { $0.upcoming == nil }.map { ($0.id, $0.target.episode) },
                   uniquingKeysWith: { first, _ in first })
    }

    public func historySubtitle(for id: MediaIdentifier) -> String? {
        guard let entry = episodeHistory.first(where: { $0.id == id }) else { return nil }
        if let total = entry.totalEpisodes { return "\(entry.watchedEpisodes) of \(total) episodes seen" }
        return "\(entry.watchedEpisodes) episodes seen"
    }

    private static func merged(_ titleRecords: [LibraryRecord], replacingWith episodeRecords: [LibraryRecord])
        -> [LibraryRecord] {
        let episodeIDs = Set(episodeRecords.map(\.id))
        return LibraryCollectionPresentation.records(
            titleRecords.filter { !episodeIDs.contains($0.id) } + episodeRecords
        )
    }

    private static func historyRecord(_ entry: EpisodeHistoryEntry) -> LibraryRecord {
        projectedRecord(
            entry.series, status: .watched, progress: 1, date: entry.watchedAt,
            watchedAt: entry.watchedAt
        )
    }

    fileprivate static func projectedRecord(
        _ item: MediaItem, status: WatchStatus, progress: Double, date: Date,
        timeSeconds: Double? = nil, watchedAt: Date? = nil
    ) -> LibraryRecord {
        LibraryRecord(
            id: item.identifier, status: status, progress: progress, timeSeconds: timeSeconds,
            addedAt: date, watchedAt: watchedAt, title: item.title, posterPath: item.posterPath,
            year: item.year, genreIDs: item.genreIDs, voteAverage: item.voteAverage, at: date
        )
    }
}
