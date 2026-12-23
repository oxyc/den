import DenKit
import Foundation

// MARK: - Continue Watching, series shape, and the backup

/// The display half of `EpisodeProgressStore`: what Continue Watching renders, the series layout it needs
/// to move past a finished episode, and the whole-store backup.
///
/// Split from the store itself so that file stays about the marks and the intent behind them. Nothing here
/// is synced state — it is a bounded cache that can be rebuilt — which is why it can live apart from the
/// journal without the two getting out of step.
extension EpisodeProgressStore {
    /// What Continue Watching needs to know about a series to move on from a finished episode: where each
    /// regular season ends and which episode aired last. Noted whenever the series' detail loads.
    struct SeriesShape: Codable, Equatable {
        var episodeCounts: [Int: Int]
        var lastAiredSeason: Int?
        var lastAiredEpisode: Int?
        var backdropPath: String?
        // A series' display, for one known only through watched flags: it has no mark, and a mark is the only
        // other place display lives. Optional so a shape persisted before these existed still decodes.
        var title: String?
        var posterPath: String?
        var voteAverage: Double?
        var originalLanguage: String?
        /// When this layout was last taken from TMDB. Absent on a shape stored before this, which reads as due.
        var notedAt: Date?
        /// When the next announced episode is due, straight from TMDB. A caught-up series with a date here need
        /// not be asked about again until that date — no interval to guess at.
        var nextAirDate: Date?

        var seasons: [Season] {
            episodeCounts.map { Season(id: TMDBID($0.key), seasonNumber: $0.key, name: "", overview: "",
                                       posterPath: nil, episodeCount: $0.value, airDate: nil) }
        }
        var lastAired: EpisodeCoord? {
            guard let lastAiredSeason, let lastAiredEpisode else { return nil }
            return EpisodeCoord(season: lastAiredSeason, episode: lastAiredEpisode)
        }
    }

    /// A Continue Watching entry — the series + which episode to resume + how far in (AUD-03).
    struct Entry: Identifiable, Equatable {
        let series: MediaItem
        let coord: EpisodeCoord
        let fraction: Double
        let stillPath: String?
        let resumeSeconds: Double
        var chosenStreamID: String?
        /// When this series was last watched. `.distantPast` for one known only through watched flags —
        /// a flag is a bare bit and carries no time.
        var updatedAt: Date = .distantPast
        /// When `coord` comes out, for a caught-up series kept on the row waiting for it; nil once it is out.
        var upcoming: ReleaseNotice?
        var id: MediaIdentifier { series.identifier }
    }

    /// A series' seen episodes against those aired, for its Watched caption. `aired` is nil whenever the stored
    /// season layout can't be trusted for a total — none noted yet, or one older than what was watched (more
    /// episodes seen than it says have aired) — and `seen` is then every regular-season episode seen.
    func episodeTally(series id: MediaIdentifier) -> (seen: Int, aired: Int?) {
        let prefix = titleKey(id) + ":"
        let finished = marks.filter { $0.key.hasPrefix(prefix) && $0.value.fraction >= LibraryRecord.watchedThreshold }
        // "tv:<id>:<season>:<episode>"; season 0 is Specials, which no count includes.
        let seen = Set(watchedKeys.filter { $0.hasPrefix(prefix) }).union(finished.keys)
            .filter { $0.dropFirst(prefix.count).split(separator: ":").first != "0" }.count
        if let shape = shapes[titleKey(id)], !shape.seasons.isEmpty {
            let state = SeriesProgress.state(seasons: shape.seasons, lastAired: shape.lastAired) { season, episode in
                isWatched(series: id, season: season, episode: episode)
            }
            if state.totalCount > 0, state.watchedCount >= seen { return (state.watchedCount, state.totalCount) }
        }
        return (seen, nil)
    }

    /// The season layouts for the assistant projection: the revision of the stored shapes, and a build of them that
    /// runs off the main actor. A copy of the shapes is all this takes on the main thread.
    func projectionLayoutSource() -> AssistantLayouts {
        let shapes = self.shapes
        return AssistantLayouts(revision: saved.shapesRevision) { Self.projectionLayouts(shapes) }
    }

    /// The season layouts this device knows, as the shared projection takes them (den-spec assistant-v1 §15), by TMDB
    /// id: where each regular season ends and which episode aired last. A series with none can still resume in the
    /// projection, but not move on to its next episode.
    nonisolated static func projectionLayouts(_ shapes: [String: SeriesShape]) -> [String: JSONValue] {
        var layouts: [String: JSONValue] = [:]
        for (key, shape) in shapes where key.hasPrefix("tv:") && !shape.episodeCounts.isEmpty {
            let seasons = shape.episodeCounts.sorted { $0.key < $1.key }.map { season, episodes in
                JSONValue.object(["season": .number(Double(season)), "episodes": .number(Double(episodes))])
            }
            let lastAired = shape.lastAired.map {
                JSONValue.object(["season": .number(Double($0.season)), "episode": .number(Double($0.episode))])
            }
            layouts[String(key.dropFirst(3))] = .object(["seasons": .array(seasons), "last_aired": lastAired ?? .null])
        }
        return layouts
    }

    /// Remember a series' season layout and newest aired episode, so Continue Watching can move past a
    /// finished episode — or drop a series that is caught up — without fetching its detail. The layout and the
    /// series' display go to the shared store (`EpisodeLibraryModel.note`); when it was asked stays on this device.
    func noteShape(_ detail: MediaDetail) {
        do {
            _ = try model.assumeIsolated { try $0.note(detail) }
        } catch {
            DenLog.shared.error(.library, "season layout not saved for \(detail.identifier): \(error)")
        }
        // Stamped on every note, including one that changes nothing: the re-ask is judged from this, so a layout
        // that came back identical must still count as asked or it would be asked again on every launch.
        local.remember(EpisodeLocalMemory.Asked(notedAt: now(), nextAirDate: detail.nextEpisodeAirDate),
                       for: titleKey(detail.identifier))
        refresh(detail.identifier)
    }

    /// Remember a series' display, so one that arrived without a name can be shown at all. No progress is touched.
    func noteDisplay(_ item: MediaItem, for id: MediaIdentifier) {
        do {
            _ = try model.assumeIsolated { try $0.noteDisplay(item) }
        } catch {
            DenLog.shared.error(.library, "series display not saved for \(id): \(error)")
        }
        refresh(id)
    }

    /// Whether this series' stored layout has to be fetched (`refreshSeriesShapes`): absent, or exhausted.
    ///
    /// Exhausted matters as much as absent. A layout is recorded when a series page loads, so it ends where
    /// the series stood that day — and a series you finished and never reopened keeps a layout with no
    /// episode after the one you watched. That is the state in which a new season, or next week's episode,
    /// can never be noticed: the row asks "what comes after E6?", the stale layout says "nothing", and the
    /// series stays out for good. Re-asking exactly the caught-up set is what lets it come back.
    nonisolated static func needsLayout(shape: SeriesShape?, state: ContinueState, now: Date) -> Bool {
        guard let shape, !shape.seasons.isEmpty else { return true }
        guard let finished = furthestFinished(state) else { return false }
        let next = SeriesProgress.episode(after: finished, in: shape.seasons, lastAired: shape.lastAired)
        // Already has an aired episode waiting, so it is in the row and the layout has nothing to add.
        if next.episode != nil, next.aired { return false }
        // TMDB told us when the next episode is due, so wait for that date rather than guess an interval:
        // nothing this series can say changes before then, and asking sooner only spends a request to be told
        // the same thing.
        if let due = shape.nextAirDate { return now >= due }
        // Nothing announced at all — the series needs renewing. TMDB lists a new season well before a date is
        // attached to it, so asking occasionally catches the announcement, and the date takes over from there.
        // Most of a library sits here for good, which is what makes this the interval worth being stingy with.
        guard let notedAt = shape.notedAt else { return true }
        return now.timeIntervalSince(notedAt) >= Self.announcementInterval
    }

    /// How often to ask a series with nothing announced beyond what has aired whether it has been renewed.
    nonisolated static let announcementInterval: TimeInterval = 90 * 24 * 60 * 60

    /// Take a title (series or movie) out of Continue Watching until it is played again. Nothing is
    /// marked watched and nothing reaches the trackers — this only hides it.
    func dismiss(_ id: MediaIdentifier) {
        do {
            _ = try model.assumeIsolated { try $0.dismissFromContinueWatching(id) }
        } catch {
            DenLog.shared.error(.library, "Continue Watching dismissal not saved for \(id): \(error)")
            return
        }
        refresh(id)
        onChange?()
    }

    /// Whether a title was dismissed at or after its last activity.
    func isDismissed(_ id: MediaIdentifier, lastActivity: Date) -> Bool {
        dismissed[titleKey(id)].map { $0 >= lastActivity } ?? false
    }

    /// When a title was last taken off Continue Watching, if it was.
    func dismissedAt(_ id: MediaIdentifier) -> Date? { dismissed[titleKey(id)] }

    /// Series you've started, as rich Continue Watching entries (AUD-03) — the resume episode +
    /// still + position — in the row's order (`ContinueItem.assemble`). Skips series without stored display
    /// (e.g. deep-linked plays). `titleWatched` is the library's view of the whole title, which this store does
    /// not hold; it is one of the policy's inputs rather than a filter applied to the result.
    func continueWatching(titleWatched: (MediaIdentifier) -> Bool = { _ in false },
                          named: (MediaIdentifier) -> MediaItem? = { _ in nil }) -> [Entry] {
        let row = ContinueItem.assemble(series: continueCandidates(titleWatched: titleWatched, named: named),
                                        movies: [], dismissedAt: { _ in nil })
        return row.compactMap { if case .episode(let entry) = $0 { return entry } else { return nil } }
    }

    /// Every nameable started series as the row weighs it. `record` is the library's record for a series, whose
    /// times place one known only by watched flags.
    func continueCandidates(titleWatched: (MediaIdentifier) -> Bool = { _ in false },
                            named: (MediaIdentifier) -> MediaItem? = { _ in nil },
                            record: (MediaIdentifier) -> LibraryRecord? = { _ in nil }) -> [ContinueCandidate] {
        continueStates().compactMap {
            outcome(seriesKey: $0.key, state: $0.value, titleWatched: titleWatched, named: named, record: record).candidate
        }
    }

    /// Every series with watch state here, from both sources: the newest mark, and the furthest watched
    /// flag that has no mark of its own. The static form takes them as values, for work off the main actor.
    func continueStates() -> [String: ContinueState] { Self.continueStates(marks: marks, watchedKeys: watchedKeys) }
    nonisolated static func continueStates(marks: [String: Mark], watchedKeys: Set<String>) -> [String: ContinueState] {
        var states: [String: ContinueState] = [:]
        for mark in marks.values {
            states["\(mark.type):\(mark.id)", default: ContinueState()].note(mark)
        }
        for episodeKey in watchedKeys where marks[episodeKey] == nil {
            let parts = episodeKey.split(separator: ":").map(String.init)
            guard parts.count == 4, let season = Int(parts[2]), let episode = Int(parts[3]) else { continue }
            states[parts[0] + ":" + parts[1], default: ContinueState()]
                .note(flag: EpisodeCoord(season: season, episode: episode))
        }
        return states
    }

    /// Why each started series is, or is not, in the row — one line for the device log.
    ///
    /// A series can be missing for want of a name or by the policy's decision, which no log line distinguished:
    /// "it is not there" was as far as anyone could get without a debugger. This reads the row `continueWatching()`
    /// builds, and the policy's own `continue_entry` reason for each series off it, so the report cannot disagree
    /// with the row it explains.
    ///
    /// The series the library's watched flag hides are named from the policy's own code for that drop, not by
    /// building the row a second time without the flag: `continueDecision` keeps one answer per series, so the
    /// second row re-asked den-core about every library-watched series, and the next real row asked again.
    func continueWatchingReport(limit: Int = 60,
                                titleWatched: (MediaIdentifier) -> Bool = { _ in false },
                                named: (MediaIdentifier) -> MediaItem? = { _ in nil }) -> String {
        let outcomes = continueStates().map { key, state in
            (key: key, outcome: outcome(seriesKey: key, state: state, titleWatched: titleWatched, named: named,
                                        record: { _ in nil }))
        }
        let candidates = outcomes.compactMap(\.outcome.candidate)
        let shown = Set(ContinueItem.assemble(series: candidates, movies: [], dismissedAt: { _ in nil }).map(\.id))
        let decisions = Dictionary(candidates.map { ($0.id, $0.row.decision) }, uniquingKeysWith: { first, _ in first })
        return Self.continueWatchingReport(outcomes, shown: shown, decisions: decisions, limit: limit)
    }

    /// The report from each series' outcome, by series key, the series on the row, and the policy's answer for each
    /// candidate; shared with the off-main projection.
    nonisolated static func continueWatchingReport(_ outcomes: [(key: String, outcome: ContinueOutcome)],
                                                   shown: Set<MediaIdentifier>,
                                                   decisions: [MediaIdentifier: ContinueDecision],
                                                   limit: Int) -> String {
        var hiddenByLibrary: [String] = []
        let dropped = outcomes
            .compactMap { key, outcome -> String? in
                switch outcome {
                case .unnamed(let why): return "\(key) \(why)"
                case .candidate(let candidate):
                    guard !shown.contains(candidate.id) else { return nil }
                    let decision = decisions[candidate.id]
                    if case .none(let code, _)? = decision, code == "title_watched" {
                        hiddenByLibrary.append(candidate.series.title)
                    }
                    return "\(key) \(decision?.reason ?? "the policy could not answer")"
                }
            }
            .sorted()
        let listed = dropped.prefix(limit).joined(separator: "; ")
        return "\(outcomes.count - dropped.count) shown, \(dropped.count) dropped [\(listed)]"
            + " | hidden by library watched: \(hiddenByLibrary.sorted().joined(separator: ", "))"
    }

    /// A started series the row can weigh, or why it cannot be on it yet.
    enum ContinueOutcome: Sendable {
        case candidate(ContinueCandidate)
        case unnamed(String)

        var candidate: ContinueCandidate? {
            if case .candidate(let candidate) = self { return candidate }
            return nil
        }
    }

    /// One nameable started series as the row weighs it (`ContinueItem.assemble`): the policy's input and its answer,
    /// and what its card shows wherever the row places it.
    struct ContinueCandidate: Sendable, Equatable {
        let row: ContinueWatching.RowSeries
        let series: MediaItem
        /// The series' newest mark, which a resume plays from.
        let mark: Mark?
        var id: MediaIdentifier { row.id }

        /// The series' card where the row placed it.
        func entry(at place: ContinueWatching.Place) -> Entry {
            let updatedAt = mark?.updatedAt ?? .distantPast
            switch place {
            case .resume(let at, let fraction):
                return Entry(series: series, coord: at, fraction: fraction, stillPath: mark?.stillPath,
                             resumeSeconds: resumeSeconds(fraction: fraction), chosenStreamID: mark?.chosenStreamID,
                             updatedAt: updatedAt)
            case .next(let at):
                return Entry(series: series, coord: at, fraction: 0, stillPath: nil, resumeSeconds: 0, updatedAt: updatedAt)
            case .upcoming(let at, let date):
                // The schedule is den-atlas's, which dates an episode by the day its service releases it.
                return Entry(series: series, coord: at, fraction: 0, stillPath: nil, resumeSeconds: 0,
                             updatedAt: updatedAt, upcoming: .out(date, service: nil))
            case .hold(let at, let fraction, let finished):
                return Entry(series: series, coord: at, fraction: fraction, stillPath: mark?.stillPath,
                             resumeSeconds: finished ? 0 : resumeSeconds(fraction: fraction),
                             chosenStreamID: mark?.chosenStreamID, updatedAt: updatedAt)
            }
        }

        /// Where the card's Play opens, by the same rule as every other episode Play (`PlaybackResume.episodeStart`).
        private func resumeSeconds(fraction: Double) -> Double {
            PlaybackResume.episodeStart(progress: fraction, seconds: mark?.timeSeconds, episodeRuntimeMinutes: nil)
        }
    }

    /// A series' watch state, from both ways it reaches this store: a resume `Mark`, and a bare watched flag
    /// (`watchedKeys`) with no mark of its own.
    ///
    /// Flags are not an edge case. A tracker pull writes nothing else (`noteWatchedFromTracker`, so a few
    /// thousand pulled episodes can't evict live resume points), the record log turns a timeless watched bit
    /// into a flag and deliberately never a mark, and the 500-mark cap demotes old marks to flags. Reading
    /// only `marks` here meant a series watched through SIMKL or on another device counted as watched
    /// everywhere in the app except the one row whose job is to offer its next episode.
    struct ContinueState {
        /// The most recently touched mark — where a resume would go.
        var mark: Mark?
        /// The episode *finished* most recently. Not the same as `mark`: watching E1-E4 and then opening E5
        /// for two seconds leaves the newest mark on E5 and the last finish on E4. Not the furthest either: a
        /// rewatch of E1 after an autoplay ran on through E2 continues at E2.
        var finishedMark: EpisodeCoord?
        var finishedAt: Date?
        var watchedFlag: EpisodeCoord?

        /// Fold in one of the series' marks.
        mutating func note(_ mark: Mark) {
            // A bulk mark stamps its episodes alike, so a tie goes to the later episode, as the shared episode store
            // orders its rows: never to whichever the dictionary happened to yield first.
            if self.mark.map({ ($0.updatedAt, $0.season, $0.episode) < (mark.updatedAt, mark.season, mark.episode) })
                ?? true { self.mark = mark }
            guard mark.fraction >= LibraryRecord.watchedThreshold else { return }
            let coord = EpisodeCoord(season: mark.season, episode: mark.episode)
            let later = finishedAt.map { at in
                (at, finishedMark?.season ?? 0, finishedMark?.episode ?? 0) < (mark.updatedAt, coord.season, coord.episode)
            } ?? true
            guard later else { return }
            finishedMark = coord
            finishedAt = mark.updatedAt
        }

        /// Fold in a watched flag for an episode with no mark of its own; the furthest one counts.
        mutating func note(flag coord: EpisodeCoord) {
            if let current = watchedFlag, (current.season, current.episode) >= (coord.season, coord.episode) { return }
            watchedFlag = coord
        }
    }

    /// One series as the row weighs it, or why it cannot be on it yet: unreadable, or still nameless (hydration
    /// fills that in and the row rebuilds).
    private func outcome(seriesKey: String, state: ContinueState,
                         titleWatched: (MediaIdentifier) -> Bool,
                         named: (MediaIdentifier) -> MediaItem?,
                         record: (MediaIdentifier) -> LibraryRecord?) -> ContinueOutcome {
        let parts = seriesKey.split(separator: ":").map(String.init)
        guard parts.count == 2, let type = MediaType(rawValue: parts[0]), let rawID = Int(parts[1]) else {
            return .unnamed("unreadable key")
        }
        let id = MediaIdentifier(rawID, type)
        return Self.outcome(id: id, state: state, shape: shapes[titleKey(id)], dismissedAt: dismissed[titleKey(id)],
                            schedule: nil, titleWatched: titleWatched(id), named: { named(id) }, record: record(id),
                            decide: { Self.continueDecision(for: seriesKey, $0, known: &continueDecisions,
                                                            decide: decideContinue) })
    }

    // swiftlint:disable function_parameter_count
    /// `outcome` from its inputs alone, so the off-main projection (`WatchedProjector`) reaches the same answer.
    /// `schedule`: when its episodes come out (`ContinueWatching.Schedule.of`); `decide`: `continueDecision`.
    nonisolated static func outcome(id: MediaIdentifier, state: ContinueState, shape: SeriesShape?,
                                    dismissedAt: Date?, schedule: ContinueWatching.Schedule?,
                                    titleWatched: Bool, named: () -> MediaItem?, record: LibraryRecord?,
                                    decide: (ContinueWatching.Input) -> ContinueDecision) -> ContinueOutcome {
        // swiftlint:enable function_parameter_count
        // A series known only by a bare watched flag has no mark to take a name from, and no shape until one is
        // fetched — so the library's own record is the last place to look before dropping it. Hydration fills
        // the shape in eventually, but eventually is a cycle spent missing from the row.
        guard let series = display(for: id, mark: state.mark, shape: shape) ?? named() else {
            return .unnamed("no name yet")
        }
        // Whether this series belongs on the row, and where, is the shared policy's to say — the same rule, reaching
        // the same answers, that the web gets from the same crate. Everything it needs is state this store holds;
        // what it does NOT hold is whether the library calls the whole title watched, which is why that arrives as
        // an argument rather than being read here.
        let input = ContinueWatching.Input(
            mark: state.mark.map {
                .init(coord: EpisodeCoord(season: $0.season, episode: $0.episode),
                      fraction: $0.fraction, at: $0.updatedAt, viewing: $0.viewing ?? 0)
            },
            finished: state.finishedMark, finishedAt: state.finishedAt, flag: state.watchedFlag,
            seasons: shape?.seasons ?? [], lastAired: shape?.lastAired,
            dismissedAt: dismissedAt, titleWatched: titleWatched, schedule: schedule)
        return .candidate(ContinueCandidate(
            row: ContinueWatching.RowSeries(id: id, input: input, decision: decide(input),
                                            progressAt: record?.progress.at, addedAt: record?.addedAt),
            series: series, mark: state.mark))
    }

    /// den-core's answer for one series, from `known` (`continueDecisions`, or a copy off the main actor) unless the
    /// input changed. A refusal is never kept.
    ///
    /// Every surface showing the row rebuilds it on each library change, and a playing movie saves its
    /// position every three seconds: asking the policy afresh for every unchanged series cost ~15,000 calls a
    /// minute across the boundary while a film played, for answers that could not have moved. The policy is
    /// pure, so the same input gets the same answer.
    nonisolated static func continueDecision(for seriesKey: String, _ input: ContinueWatching.Input,
                                             known: inout ContinueAnswers,
                                             decide: (ContinueWatching.Input) -> ContinueDecision) -> ContinueDecision {
        if let answer = known[seriesKey], answer.input == input { return answer.decision }
        let decision = decide(input)
        if case .none(let code, _) = decision, code == "refused" { return known[seriesKey]?.decision ?? decision }
        known[seriesKey] = (input, decision)
        return decision
    }

    /// Where this series is finished up to, as the policy reads it: the last finish, or a watched flag past
    /// it. Reading only the newest mark hid a series whose finished episodes were not the ones touched last.
    nonisolated private static func furthestFinished(_ state: ContinueState) -> EpisodeCoord? {
        [state.finishedMark, state.watchedFlag]
            .compactMap { $0 }
            .max { ($0.season, $0.episode) < ($1.season, $1.episode) }
    }

    /// A series' display for the row: the mark's when it has one, else the shape's (repaired from TMDB for a
    /// series known only through flags). nil means "not nameable yet" — never "don't show this series".
    nonisolated static func display(for id: MediaIdentifier, mark: Mark?, shape: SeriesShape?) -> MediaItem? {
        if let mark, !mark.title.isEmpty {
            return MediaItem(identifier: id, title: mark.title, overview: "", posterPath: mark.posterPath,
                             backdropPath: shape?.backdropPath, voteAverage: mark.voteAverage,
                             releaseDate: nil, originalLanguage: mark.originalLanguage)
        }
        guard let shape, let title = shape.title, !title.isEmpty else { return nil }
        return MediaItem(identifier: id, title: title, overview: "", posterPath: shape.posterPath,
                         backdropPath: shape.backdropPath, voteAverage: shape.voteAverage ?? 0,
                         releaseDate: nil, originalLanguage: shape.originalLanguage)
    }
}
