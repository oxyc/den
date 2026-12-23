import Foundation

/// What Continue Watching should do with one series — the shared policy's answer (den-core `continue_entry`).
///
/// `reason` comes back with every answer, including the ones that show the series. Saying why a series is
/// missing is what turned "it is not there" into a diagnosis, and it belongs next to the decision rather than
/// being reconstructed by whoever is looking.
public enum ContinueDecision: Equatable, Sendable {
    case resume(EpisodeCoord, fraction: Double, reason: String)
    case next(EpisodeCoord, reason: String)
    /// Caught up, and the next episode comes out on `date` (a calendar day at midnight UTC, as `TMDBDate` parses
    /// one), soon enough to keep the series on the row waiting for it.
    case upcoming(EpisodeCoord, date: Date, reason: String)
    /// `code` is the stable form a caller may branch on — "dismissed", "no_layout", "title_watched",
    /// "nothing_finished", "finished", "not_aired". `reason` is prose, for the log. Branching on the prose is
    /// how a client comes to treat "dismissed" as "I have not fetched the layout yet".
    case none(code: String, reason: String)

    public var reason: String {
        switch self {
        case .resume(_, _, let reason), .next(_, let reason), .upcoming(_, _, let reason), .none(_, let reason):
            return reason
        }
    }

    /// Off the row because the series is watched up to its newest aired episode ("finished", "not_aired"): caught
    /// up, which following a series rests on (`FollowedSeries`).
    public var isCaughtUpDrop: Bool {
        if case .none(let code, _) = self { return code == "finished" || code == "not_aired" }
        return false
    }
}

public enum ContinueWatching {
    public enum Answer: Sendable {
        case success(ContinueDecision)
        case refused
    }
    /// One series' watch state as the decision needs it — whatever shape the client keeps it in.
    /// Equatable so a client can ask again only when what it would ask about changed.
    public struct Input: Sendable, Equatable {
        /// The most recently touched mark: where a resume would go.
        public var mark: Mark?
        /// The episode *finished* most recently. Not the same as `mark`: opening a later episode for two
        /// seconds moves the mark without moving the front. Not the furthest: a rewatch continues from itself.
        public var finished: EpisodeCoord?
        /// When `finished` was finished. Without it the policy weighs `finished` by position, as a flag.
        public var finishedAt: Date?
        /// The furthest episode known watched with no mark of its own — a tracker import, or an evicted mark.
        public var flag: EpisodeCoord?
        /// The season layout; empty when this client has not fetched it yet.
        public var seasons: [Season]
        public var lastAired: EpisodeCoord?
        /// When the series was taken off the row, if it was.
        public var dismissedAt: Date?
        /// Whether the library holds the whole title as watched — which the episode store does not know.
        public var titleWatched: Bool
        /// When the series' episodes come out, for a series caught up to its newest aired one; nil when unknown.
        public var schedule: Schedule?

        public struct Mark: Sendable, Equatable {
            public var coord: EpisodeCoord
            public var fraction: Double
            public var at: Date
            /// Which viewing of the episode the mark sits in; above 0 it was already watched and has been started again.
            public var viewing: Int

            public init(coord: EpisodeCoord, fraction: Double, at: Date, viewing: Int = 0) {
                self.coord = coord
                self.fraction = fraction
                self.at = at
                self.viewing = viewing
            }
        }

        public init(mark: Mark? = nil, finished: EpisodeCoord? = nil, finishedAt: Date? = nil,
                    flag: EpisodeCoord? = nil, seasons: [Season] = [], lastAired: EpisodeCoord? = nil,
                    dismissedAt: Date? = nil, titleWatched: Bool = false, schedule: Schedule? = nil) {
            self.mark = mark
            self.finished = finished
            self.finishedAt = finishedAt
            self.flag = flag
            self.seasons = seasons
            self.lastAired = lastAired
            self.dismissedAt = dismissedAt
            self.titleWatched = titleWatched
            self.schedule = schedule
        }
    }

    /// The release dates the policy weighs for a caught-up series (den-core `continue_entry`'s `airing`, `today`
    /// and `ended`): which of them keeps the series on the row is the policy's to say, not this client's.
    public struct Schedule: Sendable, Equatable {
        public struct Dated: Sendable, Equatable {
            public var coord: EpisodeCoord
            /// A calendar day at midnight UTC.
            public var date: Date

            public init(coord: EpisodeCoord, date: Date) {
                self.coord = coord
                self.date = date
            }
        }

        public var episodes: [Dated]
        /// The viewer's calendar day, `YYYY-MM-DD`.
        public var today: String
        public var ended: Bool

        public init(episodes: [Dated], today: String, ended: Bool) {
            self.episodes = episodes
            self.today = today
            self.ended = ended
        }

        /// den-atlas's airing answer as the policy takes it: every episode it dates, and a season premiere as that
        /// season's first episode. nil without an answer, which leaves a caught-up series to drop as it always did.
        public static func of(_ airing: SeriesAiring?, now: Date, timeZone: TimeZone = .current) -> Schedule? {
            guard let airing else { return nil }
            var episodes = airing.episodes.map { Dated(coord: $0.coord, date: $0.date) }
            if let premiere = airing.seasonPremiere,
               !episodes.contains(where: { $0.coord == EpisodeCoord(season: premiere.season, episode: 1) }) {
                episodes.append(Dated(coord: EpisodeCoord(season: premiere.season, episode: 1), date: premiere.date))
            }
            return Schedule(episodes: episodes, today: day(now, timeZone: timeZone), ended: airing.status == .ended)
        }

        /// `of` for every series in `airing`, by its identifier. Each carries `today`, so a new day changes them all.
        public static func of(_ airing: [TMDBID: SeriesAiring], now: Date,
                              timeZone: TimeZone = .current) -> [MediaIdentifier: Schedule] {
            var schedules: [MediaIdentifier: Schedule] = [:]
            for (series, answer) in airing {
                schedules[MediaIdentifier(series.rawValue, .tv)] = of(answer, now: now, timeZone: timeZone)
            }
            return schedules
        }

        /// The newest episode out: `lastAired` (TMDB's last aired), moved forward to every dated regular episode whose
        /// day has come by `today`. TMDB dates a streaming episode by its broadcaster's slot, often days after the
        /// service released it (Dexter: Resurrection S2E4 was on Paramount+ on 20 Nov; TMDB said 22 Nov and kept
        /// S2E3 as its last aired), so without this the episode is out everywhere but in the episode list.
        /// Only ever moves forward: an episode TMDB counts as aired stays aired. den-edge `airing.ts`
        /// `airedThrough` is the same rule.
        public func airedThrough(_ lastAired: EpisodeCoord?) -> EpisodeCoord? {
            var newest = lastAired
            for dated in episodes where dated.coord.season > 0 && TMDBDate.day(dated.date) <= today {
                if let known = newest,
                   (dated.coord.season, dated.coord.episode) <= (known.season, known.episode) { continue }
                newest = dated.coord
            }
            return newest
        }

        /// `now`'s calendar day in `timeZone`, `YYYY-MM-DD`: the day a viewer there is on.
        public static func day(_ now: Date, timeZone: TimeZone) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let day = calendar.dateComponents([.year, .month, .day], from: now)
            return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
        }
    }

    /// Whether `decision`, den-core's answer when asked about `asked`, is still its answer for `input`, so a client
    /// need not ask again: the same input, or one that differs only in its `schedule` when the answer is one the
    /// schedule cannot move. den-core reads the dates only for a series caught up to its newest episode
    /// (`series.rs` `ContinueInput.airing`: "Only consulted once the series is caught up", reached from its `finished`
    /// and `not_aired` branches alone). So a resume, a `next` decided without dates, and every other drop
    /// (dismissed, title watched, nothing finished, no layout) stand. A caught-up drop, an `upcoming`, and a `next`
    /// that dates may have given are asked again.
    ///
    /// The dates arrive after the first projection at every launch, for every series that might be followed. Asking
    /// again about each of them cost the TV a second `continue_entry` per series on the row and per series behind it.
    public static func stillAnswers(_ decision: ContinueDecision, asked: Input, for input: Input) -> Bool {
        if asked == input { return true }
        var undated = input
        undated.schedule = asked.schedule
        guard undated == asked else { return false }
        switch decision {
        case .resume: return true
        case .next: return asked.schedule == nil
        case .upcoming: return false
        case .none(let code, _): return code != "finished" && code != "not_aired"
        }
    }

    /// Where the row puts one series (`row`).
    public enum Place: Sendable, Equatable {
        case resume(EpisodeCoord, fraction: Double)
        case next(EpisodeCoord)
        case upcoming(EpisodeCoord, date: Date)
        /// No season layout yet, so the series stays at its latest mark. A finished mark comes back at fraction 0
        /// with `finished`: nothing is known to offer after it, so neither a full bar nor a resume position is shown.
        case hold(EpisodeCoord, fraction: Double, finished: Bool)
    }

    /// One started series as the row weighs it: the `continue_entry` input, den-core's answer for it, and its library
    /// record's own times. The row places the series by that answer, so a client that keeps its answers per series
    /// pays one decision per write, not one per series.
    public struct RowSeries: Sendable, Equatable {
        public let id: MediaIdentifier
        public let input: Input
        public let decision: ContinueDecision
        public let progressAt: Date?
        public let addedAt: Date?
        /// Where the row puts the series, or nil when its answer keeps it off the row.
        public let place: Place?
        /// Whether the row can place this series at all; a caller need not collect the rest.
        public var mayBeOnRow: Bool { place != nil }

        public init(id: MediaIdentifier, input: Input, decision: ContinueDecision, progressAt: Date?, addedAt: Date?) {
            self.id = id
            self.input = input
            self.decision = decision
            self.progressAt = progressAt
            self.addedAt = addedAt
            place = Self.place(decision, mark: input.mark)
        }

        /// The policy's answer as a place on the row.
        ///
        /// A series with no season layout yet (`no_layout`) stays at its latest mark rather than vanishing until the
        /// layout is fetched: dropping it for that round trip is how a freshly paired or restored device lost every
        /// series it held a mark for. Only that drop is held (matching the prose once held "dismissed" too, which put
        /// a dismissed series back on the row). A finished mark comes back at fraction 0 with `finished`: nothing is
        /// known to offer after it, and a full bar would claim a finish the pending fetch is about to advance (#32).
        private static func place(_ decision: ContinueDecision, mark: Input.Mark?) -> Place? {
            switch decision {
            case .resume(let at, let fraction, _): return .resume(at, fraction: fraction)
            case .next(let at, _): return .next(at)
            case .upcoming(let at, let date, _): return .upcoming(at, date: date)
            case .none(let code, _):
                guard code == "no_layout", let mark else { return nil }
                let finished = mark.fraction >= LibraryRecord.watchedThreshold
                return .hold(mark.coord, fraction: finished ? 0 : mark.fraction, finished: finished)
            }
        }

        /// When the series was last active: the latest of its mark, its record's last play and its added time. A
        /// series known only by watched flags carries no mark of its own, and would otherwise sink to the end.
        var activity: Date {
            [input.mark?.at, progressAt, addedAt].compactMap { $0 }.max() ?? Date(timeIntervalSince1970: 0)
        }
    }

    /// An in-progress film: when it was last played, and when it was taken off the row, if it was.
    public struct RowFilm: Sendable, Equatable {
        public let id: MediaIdentifier
        public let progressAt: Date
        public let dismissedAt: Date?

        public init(id: MediaIdentifier, progressAt: Date, dismissedAt: Date?) {
            self.id = id
            self.progressAt = progressAt
            self.dismissedAt = dismissedAt
        }
    }

    /// One title on the row: a series with its `place`, or a film (`place` nil), newest first by `activity`.
    public struct RowEntry: Sendable, Equatable {
        public let id: MediaIdentifier
        public let place: Place?
        public let activity: Date
    }

    /// The Continue Watching row — who is on it, where each series is placed, and in what order — for every native
    /// screen: the TV's and the iPhone's rows both come from here, so neither assembles the row itself. Den Web keeps
    /// its own row, from the same per-series `continue_entry` answers.
    ///
    /// - A series is on the row by its `continue_entry` answer (`RowSeries.place`), and only by it. A library record
    ///   that says a series is in progress never adds it: the decision already weighed that series, and a caught-up or
    ///   dismissed one it dropped would otherwise come back. Only a *film* comes from its record, unless dismissed at
    ///   or after its last play.
    /// - Newest first, by `RowSeries.activity` for a series and the last play for a film. Ties keep series ahead of
    ///   films, then series by id, so the order does not depend on how a client holds them.
    public static func row(series: [RowSeries], films: [RowFilm]) -> [RowEntry] {
        let placed = series.compactMap { item in
            item.place.map { (id: item.id, place: Optional($0), activity: item.activity, film: false) }
        }
        let kept = films.compactMap { film in
            film.dismissedAt.map { $0 >= film.progressAt } == true
                ? nil : (id: film.id, place: Place?.none, activity: film.progressAt, film: true)
        }
        return (placed + kept).sorted { lhs, rhs in
            if lhs.activity != rhs.activity { return lhs.activity > rhs.activity }
            if lhs.film != rhs.film { return !lhs.film }
            return (lhs.id.mediaType.rawValue, lhs.id.id.rawValue) < (rhs.id.mediaType.rawValue, rhs.id.id.rawValue)
        }.map { RowEntry(id: $0.id, place: $0.place, activity: $0.activity) }
    }

    /// One series' place on the row, decided by the policy rather than by this client. What a client does with
    /// the answer — and how it stores any of the state behind it — stays its own.
    public static func decide(_ input: Input) -> ContinueDecision {
        switch answer(input) {
        case .success(let decision): return decision
        case .refused: return .none(code: "refused", reason: "the policy could not answer")
        }
    }

    /// Unlike `decide`, this preserves the boundary distinction caches need: refusal is not a successful empty
    /// answer and must be retried for identical input.
    public static func answer(_ input: Input) -> Answer {
        struct Answer: Decodable {
            let action: String
            let code: String
            let episode: SeriesProgress.Coord?
            let fraction: Double
            let date: String?
            let reason: String
        }
        var request = fields(input)
        request["op"] = .string("continue_entry")
        do {
            let answer: Answer = try SyncCore.call(request)
            switch (answer.action, answer.episode?.coord) {
            case ("upcoming", .some(let at)):
                guard let date = TMDBDate.parse(answer.date) else {
                    return .refused
                }
                return .success(.upcoming(at, date: date, reason: answer.reason))
            case ("resume", .some(let at)):
                return .success(.resume(at, fraction: answer.fraction, reason: answer.reason))
            case ("next", .some(let at)):
                return .success(.next(at, reason: answer.reason))
            default: return .success(.none(code: answer.code, reason: answer.reason))
            }
        } catch {
            // A decision that cannot be made is not "drop this series": say so and leave the row as it was.
            DenLog.shared.error(.library, "continue watching policy refused: \(DenLog.errorClass(error))")
            return .refused
        }
    }

    private static func mark(_ mark: Input.Mark?) -> JSONValue {
        guard let mark else { return .null }
        return .object(["season": .number(Double(mark.coord.season)), "episode": .number(Double(mark.coord.episode)),
                        "fraction": .number(mark.fraction), "at": .number(Double(TitleRow.milliseconds(mark.at))),
                        "viewing": .number(Double(mark.viewing))])
    }

    /// The `continue_entry` fields for `input`.
    private static func fields(_ input: Input) -> [String: JSONValue] {
        var request: [String: JSONValue] = [
            "seasons": .array(input.seasons.map {
                .object(["season": .number(Double($0.seasonNumber)),
                         "episodes": .number(Double($0.episodeCount))])
            }),
            "last_aired": coord(input.lastAired),
            "finished": finished(input.finished, at: input.finishedAt),
            "flag": coord(input.flag),
            "title_watched": .bool(input.titleWatched),
            "dismissed_at": input.dismissedAt.map { .number(Double(TitleRow.milliseconds($0))) } ?? .null,
        ]
        request["mark"] = mark(input.mark)
        if let schedule = input.schedule {
            request["airing"] = .array(schedule.episodes.map {
                .object(["season": .number(Double($0.coord.season)), "episode": .number(Double($0.coord.episode)),
                         "date": .string(TMDBDate.day($0.date))])
            })
            request["today"] = .string(schedule.today)
            request["ended"] = .bool(schedule.ended)
        }
        return request
    }

    private static func finished(_ coord: EpisodeCoord?, at: Date?) -> JSONValue {
        guard case .object(var finished) = Self.coord(coord) else { return .null }
        if let at { finished["at"] = .number(Double(TitleRow.milliseconds(at))) }
        return .object(finished)
    }

    private static func coord(_ at: EpisodeCoord?) -> JSONValue {
        guard let at else { return .null }
        return .object(["season": .number(Double(at.season)), "episode": .number(Double(at.episode))])
    }
}
