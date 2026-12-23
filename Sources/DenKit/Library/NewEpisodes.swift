import Foundation

// Policy, durable monitor state and its atomic notification transaction stay together for auditability.
// swiftlint:disable file_length

/// A series the viewer might follow, with what the library says of it (`standing`). Which of them are followed —
/// what Coming up, new episodes and their announcements are about — is den-core `new_episodes`' to say
/// (`NewEpisodePolicy.decide`), for every client.
public struct FollowedSeries: Sendable, Hashable {
    /// What the library says of a series that might be followed.
    public enum Standing: Sendable, Hashable {
        /// Listed on the Watchlist.
        case watchlist
        /// On Continue Watching at `episode`; `upcoming` when the row waits for it to come out.
        case onRow(EpisodeCoord, upcoming: Bool)
        /// Off the row, watched up to its newest aired episode (`ContinueDecision.isCaughtUpDrop`), or marked Seen as
        /// a whole.
        case caughtUp
    }

    /// A series on Continue Watching, as `from` takes it: its episode on the row, and whether the row waits for it.
    public struct RowEntry: Sendable {
        public let item: MediaItem
        public let episode: EpisodeCoord
        public let upcoming: Bool

        public init(item: MediaItem, episode: EpisodeCoord, upcoming: Bool) {
            self.item = item
            self.episode = episode
            self.upcoming = upcoming
        }
    }

    public let id: TMDBID
    public let imdb: String?
    public let title: String
    public let standing: Standing

    public init(id: TMDBID, imdb: String? = nil, title: String, standing: Standing = .watchlist) {
        self.id = id
        self.imdb = imdb
        self.title = title
        self.standing = standing
    }

    public var ref: AiringRef { AiringRef(tmdb: id, imdb: imdb) }

    /// The inputs whose change makes an overlapping real trigger semantically newer rather than a duplicate. Titles
    /// and IMDb hints do not affect viewer standing; row position, dismissal/following and authority do.
    public static func triggerIdentity(_ series: [FollowedSeries]) -> String {
        series.map { item in
            let standing = switch item.standing {
            case .watchlist: "watchlist"
            case .caughtUp: "caught-up"
            case .onRow(let episode, let upcoming):
                "row:\(episode.season):\(episode.episode):\(upcoming ? 1 : 0)"
            }
            return "\(item.id.rawValue):\(standing)"
        }.joined(separator: ",")
    }

    /// Every series that might be followed, each once, as den-core `new_episodes` lists its `candidates`: the
    /// Watchlist's, Continue Watching's, those watched up to their newest episode, and those marked Seen as a whole
    /// (`seen`, caught up unless the row says otherwise), in that order — leaving out any taken off the row since last
    /// watched (`dismissed`). den-atlas is asked about all of them, since `NewEpisodePolicy.decide` needs their dates.
    /// Empty when the policy refuses.
    public static func from(watchlist: [MediaItem], continuing: [RowEntry], caughtUp: [MediaItem],
                            seen: [MediaItem] = [], dismissed: Set<MediaIdentifier>) -> [FollowedSeries] {
        let listed = (watchlist.map { ($0, Standing.watchlist) }
            + continuing.map { ($0.item, Standing.onRow($0.episode, upcoming: $0.upcoming)) }
            + (caughtUp + seen).map { ($0, Standing.caughtUp) })
            .filter { $0.0.mediaType == .tv }
            .map { FollowedSeries(id: $0.0.tmdbID, title: $0.0.title, standing: $0.1) }
        let ids = NewEpisodePolicy.answer(listed, dismissed: dismissed.filter { $0.mediaType == .tv }.map(\.id),
                                          today: nil)?.candidates ?? []
        // The policy keeps each series' first listing, so its standing is that listing's.
        return ids.compactMap { id in listed.first { $0.id.rawValue == id } }
    }
}

/// A followed series' new episode for a viewer caught up to it: not started, and with sources found for it.
///
/// `season`/`episode` is what plays and what every surface names: the viewer's Continue Watching entry, which is
/// the newest episode itself week to week, and where they are in the season when it all came out at once (S2E1,
/// never the finale). The newest episode out, which the monitor tracks, is `released`.
public struct NewEpisode: Codable, Sendable, Equatable, Identifiable {
    public let series: TMDBID
    public let title: String
    public let season: Int
    public let episode: Int
    public let name: String?
    public let service: String?
    public let foundAt: Date
    /// The newest episode out when it was found; nil when it is `coord` (and in a mark kept before there was one).
    let releasedSeason: Int?
    let releasedEpisode: Int?

    public init(series: TMDBID, title: String, season: Int, episode: Int, name: String? = nil,
                service: String? = nil, foundAt: Date, released: EpisodeCoord? = nil) {
        self.series = series; self.title = title; self.season = season; self.episode = episode
        self.name = name; self.service = service; self.foundAt = foundAt
        let released = released.flatMap { $0 == EpisodeCoord(season: season, episode: episode) ? nil : $0 }
        releasedSeason = released?.season
        releasedEpisode = released?.episode
    }

    public var id: TMDBID { series }
    public var identifier: MediaIdentifier { MediaIdentifier(series.rawValue, .tv) }
    public var coord: EpisodeCoord { EpisodeCoord(season: season, episode: episode) }
    /// The newest episode out when this was found.
    public var released: EpisodeCoord {
        guard let releasedSeason, let releasedEpisode else { return coord }
        return EpisodeCoord(season: releasedSeason, episode: releasedEpisode)
    }
    /// "S2E1".
    public var code: String { "S\(season)E\(episode)" }
}

/// The source-list verdict that controls the durable negative throttle. Only a confirmed empty answer consumes the
/// 30-minute interval; a transport, capability or partial-answer failure remains retryable.
public enum NewEpisodeSearchResult: Sendable, Equatable {
    case found
    case notFound
    case retry
}

/// The rules for "New episode": den-core `new_episodes` decides them for every client, and this
/// client keeps only its own throttle on source searches.
public enum NewEpisodePolicy {
    /// The least time between two fresh source searches for one episode.
    public static let recheckInterval: TimeInterval = 30 * 60

    /// Whether an episode last searched at `last` may be searched again at `now`.
    public static func mayRecheck(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= recheckInterval || now < last
    }

    /// The viewer's progress in a series' Continue Watching episode: how far into it, and whether it is watched.
    /// den-core counts the episode started once it is watched or past the row's resume floor.
    public struct Progress: Sendable, Equatable {
        public let fraction: Double
        public let watched: Bool

        public init(fraction: Double, watched: Bool) {
            self.fraction = fraction
            self.watched = watched
        }
    }

    /// A followed series' new episode for a viewer caught up to it and not started on it: `coord` is what plays (the
    /// series' Continue Watching entry), `released` the newest episode out. Whether it has sources is the monitor's
    /// search.
    public struct New: Sendable, Equatable {
        public let series: TMDBID
        public let title: String
        public let coord: EpisodeCoord
        public let released: EpisodeCoord
        /// The released episode's name, when it is the one that plays.
        public let name: String?
        public let service: String?

        public init(series: TMDBID, title: String, coord: EpisodeCoord, released: EpisodeCoord,
                    name: String? = nil, service: String? = nil) {
            self.series = series; self.title = title; self.coord = coord; self.released = released
            self.name = name; self.service = service
        }
    }

    /// A followed series' next release on "Coming up": an episode, or a season's premiere (its first episode).
    public struct ComingUp: Sendable, Equatable {
        public let series: TMDBID
        public let coord: EpisodeCoord
        /// A calendar day at midnight UTC.
        public let date: Date
        public var isPremiere: Bool { coord.episode == 1 }
    }

    /// den-core's answer for one viewer: the series followed, their new episodes, and Coming up.
    public struct Decision: Sendable, Equatable {
        public let followed: [FollowedSeries]
        public let new: [New]
        public let comingUp: [ComingUp]
    }

    /// den-core `new_episodes` over `candidates` (`FollowedSeries.from`), each series' episode on Continue Watching
    /// as the row has it now (`entries`, whichever list named the series first), atlas's dates, and the viewer's
    /// progress in each of those episodes, on the viewer's day: who is followed (the Watchlist, or a series the viewer
    /// is caught up on, never one sampled once or seasons behind), each one's new episode — out within den-core's 7
    /// days, the row entry caught up to it and not started — and Coming up (each followed series' soonest release
    /// today or within 30 days). nil when the policy refuses, which says nothing about any series.
    public static func decide(_ candidates: [FollowedSeries], entries: [TMDBID: EpisodeCoord] = [:],
                              airing: [TMDBID: SeriesAiring], progress: [TMDBID: Progress] = [:], now: Date,
                              timeZone: TimeZone = .current) -> Decision? {
        let today = ContinueWatching.Schedule.day(now, timeZone: timeZone)
        guard let answer = answer(candidates, entries: entries, airing: airing, progress: progress,
                                  today: today) else { return nil }
        let byID = Dictionary(candidates.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        return Decision(
            followed: answer.followed.compactMap { byID[$0] },
            new: answer.new.compactMap { new in
                guard let series = byID[new.series] else { return nil }
                return New(series: series.id, title: series.title,
                           coord: EpisodeCoord(season: new.season, episode: new.episode),
                           released: new.released.coord, name: new.name, service: airing[series.id]?.service)
            },
            comingUp: answer.comingUp.compactMap { release in
                TMDBDate.parse(release.date).map {
                    ComingUp(series: TMDBID(release.series),
                             coord: EpisodeCoord(season: release.season, episode: release.episode), date: $0)
                }
            })
    }

    /// "Coming up" for series already known to be followed: each one's soonest release out today or within 30 days,
    /// one per series, soonest first (date, then TMDB id), a season's first episode its premiere (`decide`).
    public static func comingUp(_ airing: [TMDBID: SeriesAiring], now: Date,
                                timeZone: TimeZone = .current) -> [ComingUp] {
        let followed = airing.keys.sorted { $0.rawValue < $1.rawValue }
            .map { FollowedSeries(id: $0, title: "", standing: .watchlist) }
        return decide(followed, airing: airing, now: now, timeZone: timeZone)?.comingUp ?? []
    }

    struct Answer: Decodable {
        struct New: Decodable {
            let series: Int
            let season: Int
            let episode: Int
            let released: SeriesProgress.Coord
            let name: String?
        }

        struct Release: Decodable {
            let series: Int
            let season: Int
            let episode: Int
            let date: String
        }

        /// A followed series' newest regular episode out, today or within den-core's 7 days.
        struct Released: Decodable {
            let series: Int
            let season: Int
            let episode: Int
        }

        let candidates: [Int]
        let followed: [Int]
        let released: [Released]
        let new: [New]
        let comingUp: [Release]

        enum CodingKeys: String, CodingKey {
            case candidates, followed, released, new
            case comingUp = "coming_up"
        }
    }

    /// den-core's answer, or nil (logged) when it refuses.
    static func answer(_ series: [FollowedSeries], dismissed: [TMDBID] = [], entries: [TMDBID: EpisodeCoord] = [:],
                       airing: [TMDBID: SeriesAiring] = [:], progress: [TMDBID: Progress] = [:],
                       today: String?) -> Answer? {
        func ids(_ standing: (FollowedSeries.Standing) -> Bool) -> JSONValue {
            .array(series.filter { standing($0.standing) }.map { .number(Double($0.id.rawValue)) })
        }
        // The row as the candidates name it, each episode replaced by `entries`' where it has one, then any series
        // `entries` holds that no candidate lists by the row (one named first by the Watchlist).
        struct Row { let id: TMDBID, episode: EpisodeCoord, upcoming: Bool }
        var rows: [Row] = series.compactMap { series in
            guard case .onRow(let episode, let upcoming) = series.standing else { return nil }
            return Row(id: series.id, episode: entries[series.id] ?? episode, upcoming: upcoming)
        }
        for (id, episode) in entries.sorted(by: { $0.key.rawValue < $1.key.rawValue })
        where !rows.contains(where: { $0.id == id }) {
            rows.append(Row(id: id, episode: episode, upcoming: false))
        }
        let continuing: [JSONValue] = rows.map { row in
            let progress = progress[row.id]
            return .object(["series": .number(Double(row.id.rawValue)),
                            "season": .number(Double(row.episode.season)),
                            "episode": .number(Double(row.episode.episode)),
                            "upcoming": .bool(row.upcoming), "fraction": .number(progress?.fraction ?? 0),
                            "watched": .bool(progress?.watched ?? false)])
        }
        func episode(_ episode: SeriesAiring.Episode?) -> JSONValue {
            guard let episode else { return .null }
            var value: [String: JSONValue] = ["season": .number(Double(episode.season)),
                                              "episode": .number(Double(episode.episode)),
                                              "date": .string(TMDBDate.day(episode.date))]
            if let name = episode.name { value["name"] = .string(name) }
            return .object(value)
        }
        let dates: [JSONValue] = airing.sorted { $0.key.rawValue < $1.key.rawValue }.map { id, answer in
            .object(["series": .number(Double(id.rawValue)), "previous": episode(answer.previous),
                     "next": episode(answer.next), "upcoming": .array(answer.upcoming.map { episode($0) }),
                     "premiere": answer.seasonPremiere.map {
                         .object(["season": .number(Double($0.season)), "date": .string(TMDBDate.day($0.date))])
                     } ?? .null])
        }
        let request: [String: JSONValue] = [
            "op": .string("new_episodes"), "today": today.map(JSONValue.string) ?? .null,
            "watchlist": ids { $0 == .watchlist }, "continuing": .array(continuing),
            "caught_up": ids { $0 == .caughtUp }, "dismissed": .array(dismissed.map { .number(Double($0.rawValue)) }),
            "airing": .array(dates),
        ]
        do {
            return try SyncCore.call(request)
        } catch {
            DenLog.shared.error(.app, "new episode policy refused: \(DenLog.errorClass(error))")
            return nil
        }
    }

    /// One poster on Home's Coming up row: the series as the viewer's library names it, and its release.
    public struct ComingUpEntry: Sendable, Equatable {
        public let item: MediaItem
        public let release: ComingUp
    }

    /// Home's Coming up row, on every client: `comingUp` over the followed series' dates, each named by `item`. A
    /// followed series `item` cannot name is left out. `item` must name every series the viewer follows — a
    /// caught-up one has no title record (`FollowStanding.caughtUpItems`) — or the row loses the very series that
    /// are mostly on it.
    public static func comingUpRow(_ airing: [TMDBID: SeriesAiring], now: Date, timeZone: TimeZone = .current,
                                   item: (MediaIdentifier) -> MediaItem?) -> [ComingUpEntry] {
        comingUp(airing, now: now, timeZone: timeZone).compactMap { release in
            item(MediaIdentifier(release.series.rawValue, .tv)).map { ComingUpEntry(item: $0, release: release) }
        }
    }
}

/// Finds which of the policy's new episodes (`NewEpisodePolicy.decide`) have sources and remembers them while the
/// policy still names them. For each it runs a fresh source list search — at most every
/// `NewEpisodePolicy.recheckInterval` per episode, and no more once sources were found. Found is new. Kept in
/// `defaults`, so a background refresh's find shows in the app.
public actor NewEpisodeMonitor {
    public struct NotificationCommitReceipt: Sendable, Equatable {
        fileprivate let mark: String
        fileprivate let token: UUID
    }

    struct State: Codable, Equatable {
        var found: [NewEpisode] = []
        /// When each episode's sources were last searched, by `key(series, coord)`.
        var checked: [String: Date] = [:]
        /// Notifications already claimed by a background trigger. Kept separately from `found`: starting an
        /// episode clears its badge, but must not make the same release announce again after a relaunch.
        var notified: [String: Date] = [:]
        /// Unforgeable identity for the commit currently represented by each `notified` mark. The date remains the
        /// pruning timestamp; it cannot identify a commit because tests and production clocks may repeat a value.
        var notificationTokens: [String: UUID] = [:]

        private enum CodingKeys: String, CodingKey { case found, checked, notified, notificationTokens }

        init() {}

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            found = try values.decodeIfPresent([NewEpisode].self, forKey: .found) ?? []
            checked = try values.decodeIfPresent([String: Date].self, forKey: .checked) ?? [:]
            notified = try values.decodeIfPresent([String: Date].self, forKey: .notified) ?? [:]
            notificationTokens = try values.decodeIfPresent([String: UUID].self, forKey: .notificationTokens) ?? [:]
            alignNotificationTokens()
        }

        mutating func alignNotificationTokens() {
            notificationTokens = notificationTokens.filter { notified[$0.key] != nil }
            for mark in notified.keys where notificationTokens[mark] == nil {
                // A legacy persisted mark has no live receipt, so a fresh identity safely protects it from every
                // process-local receipt while preserving its durable notification dedupe.
                notificationTokens[mark] = UUID()
            }
        }
    }

    private struct Flight {
        let id: UUID
        let input: String
        let task: Task<[NewEpisode], Never>
        let ownership: NewEpisodeFlightOwnership
    }

    private struct CheckProgress {
        var state: State
        var fresh: [NewEpisode] = []
        var changed = false
    }

    /// Searches and notification marks are kept this many days: past den-core's 7-day new-episode window, an
    /// episode is no longer new, so its throttle and dedupe mark have nothing left to guard.
    private static let keptDays = 8

    nonisolated(unsafe) private let defaults: UserDefaults   // UserDefaults is thread-safe
    private let key: String
    private let now: @Sendable () -> Date
    private let didWrite: @Sendable () -> Void
    private var state: State
    private var flight: Flight?
    /// Delivery ownership is process-local. Only a notification center success moves a claim into `state.notified`.
    private var notificationClaims: Set<String> = []

    /// Kept in the defaults suite `suiteName` (nil: standard defaults); `scope` keeps one viewer's new episodes
    /// apart from another's (a profile id).
    public init(suiteName: String?, scope: String, retiringLegacyScopes: [String] = [],
                now: @escaping @Sendable () -> Date = { Date() },
                didWrite: @escaping @Sendable () -> Void = {}) {
        let defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.defaults = defaults
        self.key = "den.newEpisodes.v1.\(scope)"
        self.now = now
        self.didWrite = didWrite
        // A profile-only Owner key cannot be attributed to a household safely. Retire it instead of migrating its
        // marks or throttle into whichever household happens to be open after the upgrade.
        for legacyScope in retiringLegacyScopes where legacyScope != scope {
            defaults.removeObject(forKey: "den.newEpisodes.v1.\(legacyScope)")
        }
        state = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    /// The new episodes, most recently found first.
    public func current() -> [NewEpisode] { state.found }

    /// Synchronously reads previously confirmed new episodes for `scope` so UI can paint the same "New" order on
    /// frame 0 before the first `checkNewEpisodes` pass finishes.
    public static func cachedCurrent(suiteName: String?, scope: String) -> [NewEpisode] {
        let defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        let key = "den.newEpisodes.v1.\(scope)"
        return defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(State.self, from: $0) }?.found ?? []
    }

    /// Forget a series' new episode: it was started.
    public func clear(_ series: TMDBID) {
        flight?.task.cancel()
        guard state.found.contains(where: { $0.series == series }) else { return }
        state.found.removeAll { $0.series == series }
        save()
    }

    /// One pass over the policy's new episodes (`NewEpisodePolicy.Decision.new`). nil while the episode store is not
    /// open yet: an unopened store's empty row says nothing about anyone being behind, so the pass does nothing —
    /// keeps every mark, searches nothing, starts no recheck wait — and the next pass after it opens decides. A mark
    /// the policy no longer names (started, behind, superseded, or past its window) goes. `search` runs a fresh
    /// source list search for the episode that plays and says whether any source was found — a list only, never a
    /// play link. Returns the episodes this pass found new, for a notification.
    @discardableResult
    public func check(_ news: [NewEpisodePolicy.New]?,
                      search: @escaping @Sendable (TMDBID, EpisodeCoord) async -> Bool,
                      isCurrent: @escaping @Sendable () async -> Bool = { true }) async -> [NewEpisode] {
        await check(news, search: { series, coord in await search(series, coord) ? .found : .notFound },
                    isCurrent: isCurrent)
    }

    /// `check` with the source search's whole verdict: a retryable one does not consume the negative throttle.
    /// `authoritySeries` (default: `news`' series) and `commitAuthority` fence which series' state this pass may keep.
    @discardableResult
    public func check(_ news: [NewEpisodePolicy.New]?,
                      search: @escaping @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult,
                      inputAuthority: String = "",
                      authoritySeries: [TMDBID]? = nil,
                      commitAuthority: @escaping @Sendable ([TMDBID]) async -> Set<TMDBID>? = { Set($0) },
                      isCurrent: @escaping @Sendable () async -> Bool = { true }) async
        -> [NewEpisode] {
        await coalescedCheck(news, search: search, inputAuthority: inputAuthority, authoritySeries: authoritySeries,
                             commitAuthority: commitAuthority, isCurrent: isCurrent)
    }

    /// Atomically claims notification delivery. Existing found-but-unnotified episodes are included so a denied,
    /// failed or cancelled delivery is retried by a later background pass even when the source check finds nothing
    /// new. Claims are deliberately transient; `commitNotification` is the only durable dedupe write.
    public func claimNotifications(_ episodes: [NewEpisode]) async -> [NewEpisode] {
        while let active = flight {
            _ = await active.task.value
            finish(active.id)
        }
        var claimed: [NewEpisode] = []
        let live = Set(state.found.map { Self.key($0.series, $0.coord) })
        let requested = Set(episodes.map { Self.key($0.series, $0.coord) })
        let candidates = episodes + state.found.filter { !requested.contains(Self.key($0.series, $0.coord)) }
        for episode in candidates {
            let mark = Self.key(episode.series, episode.coord)
            guard live.contains(mark), state.notified[mark] == nil, notificationClaims.insert(mark).inserted else {
                continue
            }
            claimed.append(episode)
        }
        return claimed
    }

    /// Commits durable notification dedupe only after the system notification center accepted delivery.
    @discardableResult
    public func commitNotification(_ episode: NewEpisode) -> NotificationCommitReceipt? {
        let mark = Self.key(episode.series, episode.coord)
        guard notificationClaims.remove(mark) != nil,
              state.found.contains(where: { Self.key($0.series, $0.coord) == mark }),
              state.notified[mark] == nil else { return nil }
        let committedAt = now()
        let token = UUID()
        state.notified[mark] = committedAt
        state.notificationTokens[mark] = token
        save()
        return NotificationCommitReceipt(mark: mark, token: token)
    }

    /// Rolls back only the delivery represented by `receipt`. A restored-authority delivery can never be erased by
    /// an older task after it has replaced the same episode's notification mark.
    @discardableResult
    public func retractNotification(_ receipt: NotificationCommitReceipt) -> Bool {
        guard state.notificationTokens[receipt.mark] == receipt.token else { return false }
        state.notified.removeValue(forKey: receipt.mark)
        state.notificationTokens.removeValue(forKey: receipt.mark)
        save()
        return true
    }

    /// Releases a denied, failed or cancelled delivery without a durable write so a later pass retries it.
    public func releaseNotification(_ episode: NewEpisode) {
        notificationClaims.remove(Self.key(episode.series, episode.coord))
    }

    /// Whether the composition root may release its retained reference. A monitor with either a check flight or a
    /// notification claim must stay retained so coalescing and the claim/commit transaction keep one actor owner.
    public func isIdleForRetirement() -> Bool {
        flight == nil && notificationClaims.isEmpty
    }

    /// The number of live consumers of the coalesced check, used by deterministic concurrency regressions.
    func activeFlightWaiterCount() -> Int { flight?.ownership.count ?? 0 }

    // swiftlint:disable:next function_parameter_count
    private func coalescedCheck(_ news: [NewEpisodePolicy.New]?,
                                search: @escaping @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult,
                                inputAuthority: String,
                                authoritySeries: [TMDBID]?,
                                commitAuthority: @escaping @Sendable ([TMDBID]) async -> Set<TMDBID>?,
                                isCurrent: @escaping @Sendable () async -> Bool) async
        -> [NewEpisode] {
        let newsIdentity = news?.map {
            "\($0.series.rawValue):\($0.coord.season):\($0.coord.episode):\($0.released.season):\($0.released.episode)"
        }.joined(separator: ",") ?? "unavailable"
        let input = "\(newsIdentity)|\(inputAuthority)"
        if let active = flight, active.input == input, !active.task.isCancelled {
            active.ownership.retain()
            return await wait(for: active)
        }
        if let replaced = flight {
            replaced.task.cancel()
        }
        let id = UUID()
        let task = Task { [self] in
            await performCheck(news, search: search,
                               authoritySeries: authoritySeries ?? (news ?? []).map(\.series),
                               commitAuthority: commitAuthority, isCurrent: isCurrent)
        }
        let active = Flight(id: id, input: input, task: task, ownership: NewEpisodeFlightOwnership())
        flight = active
        return await wait(for: active)
    }

    private func wait(for active: Flight) async -> [NewEpisode] {
        await withTaskCancellationHandler(operation: {
            let answer = await active.task.value
            finish(active.id)
            return Task.isCancelled ? [] : answer
        }, onCancel: {
            if active.ownership.abandon() { active.task.cancel() }
        })
    }

    private func finish(_ id: UUID) {
        if flight?.id == id { flight = nil }
    }

    private func performCheck(_ news: [NewEpisodePolicy.New]?,
                              search: @escaping @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult,
                              authoritySeries: [TMDBID],
                              commitAuthority: @escaping @Sendable ([TMDBID]) async -> Set<TMDBID>?,
                              isCurrent: @escaping @Sendable () async -> Bool) async
        -> [NewEpisode] {
        guard let news else { return [] }
        guard !Task.isCancelled, await isCurrent() else { return [] }
        let at = now()
        var progress = removingGone(from: CheckProgress(state: state), news: news)
        guard let searched = await findingFresh(from: progress, news: news, at: at, search: search,
                                                isCurrent: isCurrent) else { return [] }
        progress = pruning(searched, at: at)
        let checkedSeries = progress.state.checked.keys.compactMap { key -> TMDBID? in
            guard let separator = key.firstIndex(of: ":"),
                  let value = Int(key[..<separator]) else { return nil }
            return TMDBID(value)
        }
        let authorityIDs = Set(authoritySeries)
            .union(progress.state.found.lazy.map(\.series))
            .union(checkedSeries)
        let orderedAuthority = authorityIDs.sorted { $0.rawValue < $1.rawValue }
        guard !Task.isCancelled, let retained = await commitAuthority(orderedAuthority) else { return [] }
        let retired = authorityIDs.subtracting(retained)
        if !retired.isEmpty {
            let retiredValues = Set(retired.map(\.rawValue))
            let foundCount = progress.state.found.count
            let checkedCount = progress.state.checked.count
            progress.state.found.removeAll { retired.contains($0.series) }
            progress.state.checked = progress.state.checked.filter { key, _ in
                guard let separator = key.firstIndex(of: ":"),
                      let value = Int(key[..<separator]) else { return true }
                return !retiredValues.contains(value)
            }
            progress.fresh.removeAll { retired.contains($0.series) }
            if progress.state.found.count != foundCount || progress.state.checked.count != checkedCount {
                progress.changed = true
            }
        }
        // The pass mutates only its local snapshot until this fence. It is the last authority check before the
        // durable monitor publication. `commitAuthority` batches the global and per-title decision, and there is no
        // further suspension before this actor commits the filtered state.
        // Notification commits and retractions can interleave while this pass awaits Atlas. The check never creates
        // either one, so take that transaction state live rather than resurrecting a retracted snapshot. Then prune
        // its dates and tokens together before publishing the rest of this check.
        progress.state.notified = state.notified
        progress.state.notificationTokens = state.notificationTokens
        progress = pruningNotifications(progress, at: at)
        state = progress.state
        notificationClaims.formIntersection(Set(state.found.map { Self.key($0.series, $0.coord) }))
        if progress.changed { save() }
        return progress.fresh
    }

    /// A mark the policy no longer names as the same episode out of the same release goes: the series is not
    /// followed or is behind, its entry moved on or was started, a newer episode came out, or it aged out.
    private func removingGone(from initial: CheckProgress, news: [NewEpisodePolicy.New]) -> CheckProgress {
        var progress = initial
        for found in progress.state.found where !news.contains(where: {
            $0.series == found.series && $0.coord == found.coord && $0.released == found.released
        }) {
            progress.state.found.removeAll { $0 == found }
            progress.changed = true
        }
        return progress
    }

    private func findingFresh(from initial: CheckProgress, news: [NewEpisodePolicy.New], at: Date,
                              search: @escaping @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult,
                              isCurrent: @escaping @Sendable () async -> Bool) async
        -> CheckProgress? {
        var progress = initial
        for candidate in news where !progress.state.found.contains(where: { $0.series == candidate.series }) {
            let mark = Self.key(candidate.series, candidate.coord)
            guard NewEpisodePolicy.mayRecheck(last: progress.state.checked[mark], now: at) else { continue }
            guard !Task.isCancelled, await isCurrent() else { return nil }
            let result = await search(candidate.series, candidate.coord)
            // A transport can return after cancellation. Revalidate the exact source authority before admitting
            // either a positive mark or the durable 30-minute confirmed-empty throttle.
            guard !Task.isCancelled, await isCurrent() else { return nil }
            guard result != .retry else { continue }
            progress.state.checked[mark] = at
            progress.changed = true
            guard result == .found else { continue }
            let new = NewEpisode(series: candidate.series, title: candidate.title, season: candidate.coord.season,
                                 episode: candidate.coord.episode, name: candidate.name, service: candidate.service,
                                 foundAt: at, released: candidate.released)
            DenLog.shared.info(.app, "new episode: \(candidate.series) \(new.code) is out with sources")
            progress.state.found.insert(new, at: 0)
            progress.fresh.append(new)
        }
        return progress
    }

    private func pruning(_ initial: CheckProgress, at: Date) -> CheckProgress {
        var progress = initial
        let horizon = at.addingTimeInterval(-Double(Self.keptDays) * 86_400)
        let kept = progress.state.checked.filter { $0.value >= horizon }
        if kept.count != progress.state.checked.count { progress.state.checked = kept; progress.changed = true }
        return progress
    }

    private func pruningNotifications(_ initial: CheckProgress, at: Date) -> CheckProgress {
        var progress = initial
        let horizon = at.addingTimeInterval(-Double(Self.keptDays) * 86_400)
        let claims = progress.state.notified.filter { $0.value >= horizon }
        if claims.count != progress.state.notified.count {
            progress.state.notified = claims
            progress.state.notificationTokens = progress.state.notificationTokens.filter { claims[$0.key] != nil }
            progress.changed = true
        }
        progress.state.alignNotificationTokens()
        return progress
    }

    static func key(_ series: TMDBID, _ coord: EpisodeCoord) -> String {
        "\(series.rawValue):\(coord.season):\(coord.episode)"
    }

    private func save() {
        do {
            defaults.set(try JSONEncoder().encode(state), forKey: key)
            didWrite()
        } catch {
            DenLog.shared.warning(.app, "new episodes not kept: \(DenLog.errorClass(error))")
        }
    }
}
