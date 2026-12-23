import Foundation

/// One new-episode pass, as every Apple client runs it: den-atlas's dates for the follow candidates, the row brought
/// up to those dates, den-core's decision (`NewEpisodePolicy.decide`) and the monitor's source searches. Each app
/// hands in how it reaches its own pieces — its atlas, its row, its episode progress, its source search and the fences
/// that say the pass still speaks for the open profile — and publishes the outcome itself. `Input` is whatever the app
/// read the row with and needs again to publish (`Dated.input`).
public struct NewEpisodePass<Input: Sendable>: Sendable {
    /// The row once it holds the dates: the candidates and each series' episode on it, read again, with the search
    /// and the fences a pass over them keeps.
    public struct Dated: Sendable {
        public let candidates: [FollowedSeries]
        /// Each series' episode on Continue Watching; nil while the episode store is not open, when an empty row says
        /// nothing about anyone.
        public let entries: [TMDBID: EpisodeCoord]?
        public let input: Input
        /// What, besides the policy's answer, makes an overlapping pass a different one (`NewEpisodeMonitor.check`).
        public let inputAuthority: String
        /// A fresh source list search for the episode that plays — never a play link.
        public let search: @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult
        /// Which of the series this pass may keep state for, asked just before the monitor commits.
        public let commitAuthority: @Sendable ([TMDBID]) async -> Set<TMDBID>?
        public let isCurrent: @Sendable () async -> Bool

        public init(candidates: [FollowedSeries], entries: [TMDBID: EpisodeCoord]?, input: Input,
                    inputAuthority: String = "",
                    search: @escaping @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult,
                    commitAuthority: @escaping @Sendable ([TMDBID]) async -> Set<TMDBID>? = { Set($0) },
                    isCurrent: @escaping @Sendable () async -> Bool) {
            self.candidates = candidates
            self.entries = entries
            self.input = input
            self.inputAuthority = inputAuthority
            self.search = search
            self.commitAuthority = commitAuthority
            self.isCurrent = isCurrent
        }
    }

    /// What a pass found: the episodes found new by it (for a notification), every new episode the monitor holds,
    /// the series followed, atlas's dates, and the app's own read of the row.
    public struct Outcome: Sendable {
        public let fresh: [NewEpisode]
        public let current: [NewEpisode]
        public let followed: [FollowedSeries]
        public let airing: [TMDBID: SeriesAiring]
        public let input: Input
    }

    /// atlas's dates for these series; nil once the pass is no longer current.
    let airing: @Sendable ([AiringRef]) async -> [TMDBID: SeriesAiring]?
    /// Gives the row the dates and reads it again; nil once the pass is no longer current.
    let dated: @Sendable ([TMDBID: SeriesAiring]) async -> Dated?
    /// The viewer's progress in one series' row episode.
    let progress: @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodePolicy.Progress
    /// The series whose monitor state this pass speaks for (default: those the policy names new).
    let authoritySeries: [TMDBID]?
    let now: @Sendable () -> Date

    public init(airing: @escaping @Sendable ([AiringRef]) async -> [TMDBID: SeriesAiring]?,
                dated: @escaping @Sendable ([TMDBID: SeriesAiring]) async -> Dated?,
                progress: @escaping @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodePolicy.Progress,
                authoritySeries: [TMDBID]? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.airing = airing
        self.dated = dated
        self.progress = progress
        self.authoritySeries = authoritySeries
        self.now = now
    }

    /// The pass over `candidates` (`FollowedSeries.from`), its searches and marks kept by `monitor`. nil when it
    /// stopped being current, or the policy refused; the caller then publishes nothing.
    public func run(_ candidates: [FollowedSeries], monitor: NewEpisodeMonitor) async -> Outcome? {
        guard let answers = await airing(candidates.map(\.ref)), !Task.isCancelled,
              let dated = await dated(answers), await dated.isCurrent() else { return nil }
        var progress: [TMDBID: NewEpisodePolicy.Progress] = [:]
        for (series, coord) in dated.entries ?? [:] {
            progress[series] = await self.progress(series, coord)
        }
        guard !Task.isCancelled, await dated.isCurrent(),
              let decision = NewEpisodePolicy.decide(dated.candidates, entries: dated.entries ?? [:],
                                                     airing: answers, progress: progress, now: now()) else {
            return nil
        }
        let fresh = await monitor.check(dated.entries == nil ? nil : decision.new, search: dated.search,
                                        inputAuthority: dated.inputAuthority, authoritySeries: authoritySeries,
                                        commitAuthority: dated.commitAuthority, isCurrent: dated.isCurrent)
        return Outcome(fresh: fresh, current: await monitor.current(), followed: decision.followed,
                       airing: answers, input: dated.input)
    }
}
