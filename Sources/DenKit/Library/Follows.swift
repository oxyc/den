import Foundation

/// Follows and the updates list (den-spec wire/follows-v1.md): the two profile settings rows, and the events every
/// device derives alike from what a profile follows and the public facts it already fetches. Pure: no clock, no
/// fetch. den-edge `web/src/lib/follows.ts` is the same rule; both are held to the spec's vectors.
public enum Follows {
    public static let followsRow = "follows"
    public static let updatesRow = "updates"
    public static let returnsDays = 90
    public static let releaseDays = 30
    static let retentionMS: Int64 = 180 * 86_400_000
    static let updatesLimit = 2_000

    public enum Kind: String, Sendable, CaseIterable { case tv, movie, person }

    public static func key(_ kind: Kind, _ id: Int) -> String { "\(kind.rawValue):\(id)" }

    /// A follow key's kind and id, or nil for a key v1 does not know (kept, never interpreted).
    public static func parse(_ key: String) -> (kind: Kind, id: Int)? {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let kind = Kind(rawValue: String(parts[0])) else { return nil }
        let digits = parts[1]
        guard (1...16).contains(digits.count), digits.first != "0", digits.allSatisfy(\.isASCII),
              digits.allSatisfy(\.isNumber), let id = Int(digits), id <= maxSafeInteger else { return nil }
        return (kind, id)
    }

    /// §1: the active follows, key → since (Unix ms).
    public static func active(_ values: [String: ConfigValue?]) -> [String: Int64] {
        var active: [String: Int64] = [:]
        for (key, value) in values {
            guard parse(key) != nil, case .int(let since)? = value, (0...maxSafeInteger).contains(since) else {
                continue
            }
            active[key] = Int64(since)
        }
        return active
    }

    /// §1: event id → read/dismissed, ignoring marks past retention.
    public static func marks(_ values: [String: WireStamped<ConfigValue?>], now: Int64) -> [String: UpdateMark] {
        var marks: [String: UpdateMark] = [:]
        for (id, setting) in values where setting.at.t >= now - retentionMS {
            if case .string(let raw)? = setting.value, let mark = UpdateMark(rawValue: raw) { marks[id] = mark }
        }
        return marks
    }

    /// §1: what a writer keeps of the row's settings before adding its own.
    public static func pruned(_ values: [String: WireStamped<ConfigValue?>], now: Int64)
        -> [String: WireStamped<ConfigValue?>] {
        let kept = values.filter { $0.value.at.t >= now - retentionMS }
            .sorted { $0.value.at > $1.value.at }
            .prefix(updatesLimit)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    /// §3: the profile's events, newest first, with its marks applied.
    public static func derive(today: String, follows: [String: Int64], facts: UpdateFacts,
                              marks: [String: UpdateMark] = [:]) -> UpdatesList {
        guard let now = dayNumber(today) else { return UpdatesList(events: []) }
        var found: [String: UpdateEvent] = [:]
        func add(_ event: UpdateEvent, via key: String) {
            if var held = found[event.id] {
                if !held.via.contains(key) { held.via.append(key) }
                found[event.id] = held
            } else {
                var event = event
                event.via = [key]
                found[event.id] = event
            }
        }
        for key in follows.keys.sorted(by: bytesBefore) {
            guard let (kind, id) = parse(key), let since = follows[key] else { continue }
            let base = Int(floor(Double(since) / 86_400_000))
            let events = switch kind {
            case .tv: seriesEvents(id, base: base, now: now, facts: facts)
            case .movie: filmEvents(id, base: base, now: now, facts: facts)
            case .person: personEvents(id, base: base, now: now, follows: follows, facts: facts)
            }
            for event in events { add(event, via: key) }
        }
        let events = found.values
            .filter { marks[$0.id] != .dismissed }
            .map { event -> UpdateEvent in
                var event = event
                event.via.sort(by: bytesBefore)
                event.read = marks[event.id] == .read
                return event
            }
            .sorted { $0.date != $1.date ? $0.date > $1.date : bytesBefore($0.id, $1.id) }
        return UpdatesList(events: events)
    }

    /// §3 for a followed series: its new episode, and its next season's return.
    private static func seriesEvents(_ id: Int, base: Int, now: Int, facts: UpdateFacts) -> [UpdateEvent] {
        guard let airing = facts.airing[id] else { return [] }
        let source = airing.source == "tvmaze" ? "tvmaze" : "tmdb"
        var events: [UpdateEvent] = []
        // The new episode is den-core `new_episodes`' `released` (the window Home's New badge reads), dated by atlas's
        // listing of it.
        if let released = facts.released[id],
           let dated = airing.episodes.first(where: { $0.season == released.season && $0.episode == released.episode }),
           let day = dayNumber(dated.date), day > base {
            events.append(UpdateEvent(id: "episode:tv:\(id):\(released.season):\(released.episode)", type: .episode,
                                      title: WireTitle(type: .tv, id: id), season: released.season,
                                      episode: released.episode, date: isoDay(day), source: source,
                                      observedAt: airing.observedAt))
        }
        if let premiere = airing.premiere, premiere.season >= 1, let day = dayNumber(premiere.date),
           day - now >= 1, day - now <= returnsDays, day > base {
            events.append(UpdateEvent(id: "returns:tv:\(id):\(premiere.season)", type: .returns,
                                      title: WireTitle(type: .tv, id: id), season: premiere.season,
                                      date: isoDay(day), source: source, observedAt: airing.observedAt))
        }
        return events
    }

    /// §3 for a followed film: its release.
    private static func filmEvents(_ id: Int, base: Int, now: Int, facts: UpdateFacts) -> [UpdateEvent] {
        guard let film = facts.films[id], let day = dayNumber(film.date),
              now - day >= 0, now - day <= releaseDays, day > base else { return [] }
        return [UpdateEvent(id: "release:movie:\(id)", type: .release, title: WireTitle(type: .movie, id: id),
                            date: isoDay(day), source: "tmdb", observedAt: film.observedAt)]
    }

    /// §3 for a followed person: each title of theirs released, but not a series also followed itself.
    private static func personEvents(_ id: Int, base: Int, now: Int, follows: [String: Int64],
                                     facts: UpdateFacts) -> [UpdateEvent] {
        guard let credits = facts.credits[id] else { return [] }
        return credits.titles.compactMap { title, date in
            guard title.id >= 1, title.type != .person,
                  title.type != .tv || follows[Self.key(.tv, title.id)] == nil,
                  let day = dayNumber(date), now - day >= 0, now - day <= releaseDays, day > base else { return nil }
            return UpdateEvent(id: "release:\(title.type.rawValue):\(title.id)", type: .release, title: title,
                               date: isoDay(day), source: "tmdb", observedAt: credits.observedAt)
        }
    }

    private static let maxSafeInteger = 9_007_199_254_740_991

    private static func bytesBefore(_ lhs: String, _ rhs: String) -> Bool {
        Array(lhs.utf8).lexicographicallyPrecedes(Array(rhs.utf8))
    }

    /// A whole calendar day `YYYY-MM-DD` as days since 1970-01-01; nil for anything coarser or invalid.
    static func dayNumber(_ text: String?) -> Int? {
        guard let text, text.utf8.count == 10 else { return nil }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month) else { return nil }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[month - 1]).contains(day) else { return nil }
        // Days from the civil date (H. Hinnant's algorithm), so no calendar or time zone is involved.
        let shifted = month <= 2 ? year - 1 : year
        let era = (shifted >= 0 ? shifted : shifted - 399) / 400
        let yearOfEra = shifted - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    static func isoDay(_ day: Int) -> String {
        TMDBDate.day(Date(timeIntervalSince1970: Double(day) * 86_400))
    }

    /// The viewer's calendar day, `YYYY-MM-DD`: the day den-core's `new_episodes` is asked about.
    public static func localDay(_ now: Date = Date(), timeZone: TimeZone = .current) -> String {
        ContinueWatching.Schedule.day(now, timeZone: timeZone)
    }

    /// §1: the `follows` members a follow or unfollow writes, given the group now; none when nothing changes.
    /// Following what is already followed keeps its baseline.
    public static func followEdit(_ key: String, _ follow: Bool, in current: [String: ConfigValue?],
                                  now: Date) -> [String: ConfigValue?] {
        guard parse(key) != nil, follow != (active(current)[key] != nil) else { return [:] }
        return [key: follow ? .int(Int(now.timeIntervalSince1970 * 1000)) : nil]
    }

    /// §1: the `updates` members marking `ids` writes, given the group now; those already so marked are left out.
    public static func markEdit(_ ids: [String], _ mark: UpdateMark,
                                in current: [String: ConfigValue?]) -> [String: ConfigValue?] {
        var edit: [String: ConfigValue?] = [:]
        for id in ids {
            if case .some(.string(let raw)?) = current[id], raw == mark.rawValue { continue }
            edit.updateValue(.string(mark.rawValue), forKey: id)
        }
        return edit
    }
}

public enum UpdateMark: String, Sendable, Hashable { case read, dismissed }

extension UpdateFacts.Airing {
    /// Atlas's answer as derivation reads it.
    public init(_ airing: SeriesAiring, observedAt: Int64) {
        let listed = [airing.previous, airing.next].compactMap { $0 } + airing.upcoming
        self.init(source: airing.source, observedAt: observedAt,
                  episodes: listed.map { .init(season: $0.season, episode: $0.episode, date: TMDBDate.day($0.date)) },
                  premiere: airing.seasonPremiere.map { (season: $0.season, date: TMDBDate.day($0.date)) })
    }
}

/// One reconcile (follows-v1 §5): every followed title's facts through the caches the callers already use, once
/// each. A fact that could not be fetched is left out; it lists nothing and removes nothing.
public enum UpdatesReconcile {
    /// On the main actor, where both apps' screens and their fetchers live.
    @MainActor
    public static func facts(
        follows: [String: Int64], now: Date = Date(), timeZone: TimeZone = .current,
        airing: ([AiringRef]) async -> [TMDBID: SeriesAiring],
        release: (_ film: Int) async -> Date?,
        credits: (_ person: Int) async -> [(WireTitle, Date?)]?
    ) async -> UpdateFacts {
        let parsed = follows.keys.compactMap(Follows.parse)
        let ids = { (kind: Follows.Kind) in parsed.filter { $0.kind == kind }.map(\.id).sorted() }
        let observedAt = Int64(now.timeIntervalSince1970 * 1000)
        var facts = UpdateFacts()
        let series = ids(.tv)
        if !series.isEmpty {
            let answers = await airing(series.map { AiringRef(tmdb: TMDBID($0)) })
            for (id, answer) in answers {
                facts.airing[id.rawValue] = UpdateFacts.Airing(answer, observedAt: observedAt)
            }
            facts.released = released(answers, today: Follows.localDay(now, timeZone: timeZone))
        }
        for film in ids(.movie) {
            if let date = await release(film) {
                facts.films[film] = UpdateFacts.Release(date: TMDBDate.day(date), observedAt: observedAt)
            }
        }
        for person in ids(.person) {
            guard let titles = await credits(person) else { continue }
            facts.credits[person] = UpdateFacts.Credits(
                observedAt: observedAt, titles: titles.map { ($0.0, $0.1.map(TMDBDate.day)) })
        }
        return facts
    }

    /// Each followed series' newest episode out, today or within den-core's 7 days: `new_episodes`' `released`, asked
    /// with every followed series on the watchlist and nothing on the row, as den-edge's Updates store asks it. Empty
    /// (logged) when the policy refuses.
    static func released(_ airing: [TMDBID: SeriesAiring], today: String) -> [Int: EpisodeCoord] {
        guard !airing.isEmpty else { return [:] }
        let followed = airing.keys.sorted { $0.rawValue < $1.rawValue }
            .map { FollowedSeries(id: $0, title: "", standing: .watchlist) }
        let answer = NewEpisodePolicy.answer(followed, airing: airing, today: today)
        var released: [Int: EpisodeCoord] = [:]
        for episode in answer?.released ?? [] {
            released[episode.series] = EpisodeCoord(season: episode.season, episode: episode.episode)
        }
        return released
    }
}

/// A profile's follows and update marks as its own preferences store keeps them, and as the record log's `follows`
/// and `updates` groups carry them (follows-v1 §1). An unfollow is kept, as -1, so it reaches the other devices as
/// a cleared setting; a mark keeps the time it was made here, so retention needs no stamp.
public enum FollowDefaults {
    public static let followsKey = "den.follows"
    public static let marksKey = "den.updates"
    public static let markedAtKey = "den.updates.at"
    public static let keys: Set<String> = [followsKey, marksKey, markedAtKey]

    /// The active follows, key → since.
    public static func follows(_ defaults: UserDefaults) -> [String: Int64] {
        Follows.active(followSettings(defaults))
    }

    /// The marks still within retention.
    public static func marks(_ defaults: UserDefaults, now: Date = Date()) -> [String: UpdateMark] {
        let cutoff = Int(now.timeIntervalSince1970 * 1000) - Int(Follows.retentionMS)
        let at = defaults.dictionary(forKey: markedAtKey) as? [String: Int] ?? [:]
        var marks: [String: UpdateMark] = [:]
        for (id, raw) in defaults.dictionary(forKey: marksKey) as? [String: String] ?? [:]
        where (at[id] ?? 0) >= cutoff {
            if let mark = UpdateMark(rawValue: raw) { marks[id] = mark }
        }
        return marks
    }

    /// The two groups as `SettingsSyncing.settings()` hands them to the log.
    public static func settings(_ defaults: UserDefaults, now: Date = Date()) -> [String: [String: ConfigValue?]] {
        [Follows.followsRow: followSettings(defaults),
         Follows.updatesRow: marks(defaults, now: now).mapValues { .string($0.rawValue) }]
    }

    /// Another device's follows and marks, as the log hands them over.
    public static func apply(_ changes: [String: [String: ConfigValue?]], to defaults: UserDefaults,
                             now: Date = Date()) {
        if let follows = changes[Follows.followsRow] {
            var stored = defaults.dictionary(forKey: followsKey) as? [String: Int] ?? [:]
            for (key, value) in follows where Follows.parse(key) != nil {
                if case .int(let since)? = value, since >= 0 { stored[key] = since } else { stored[key] = -1 }
            }
            defaults.set(stored, forKey: followsKey)
        }
        if let marks = changes[Follows.updatesRow] {
            var stored = defaults.dictionary(forKey: marksKey) as? [String: String] ?? [:]
            var at = defaults.dictionary(forKey: markedAtKey) as? [String: Int] ?? [:]
            for (id, value) in marks {
                if case .string(let raw)? = value, UpdateMark(rawValue: raw) != nil {
                    stored[id] = raw
                    at[id] = Int(now.timeIntervalSince1970 * 1000)
                } else {
                    stored[id] = nil
                    at[id] = nil
                }
            }
            defaults.set(stored, forKey: marksKey)
            defaults.set(at, forKey: markedAtKey)
        }
    }

    /// Follow or unfollow here. Following what is already followed keeps its baseline (§1).
    public static func setFollow(_ key: String, _ follow: Bool, in defaults: UserDefaults, now: Date = Date()) {
        let edit = Follows.followEdit(key, follow, in: followSettings(defaults), now: now)
        guard !edit.isEmpty else { return }
        apply([Follows.followsRow: edit], to: defaults, now: now)
    }

    /// Mark updates here, dropping marks past retention as the row's writer must.
    public static func mark(_ ids: [String], _ mark: UpdateMark, in defaults: UserDefaults, now: Date = Date()) {
        let kept = marks(defaults, now: now)
        guard ids.contains(where: { kept[$0] != mark }) else { return }
        var stored = kept.mapValues(\.rawValue)
        let held = defaults.dictionary(forKey: markedAtKey) as? [String: Int] ?? [:]
        var at = held.filter { stored[$0.key] != nil }
        for id in ids {
            stored[id] = mark.rawValue
            at[id] = Int(now.timeIntervalSince1970 * 1000)
        }
        defaults.set(stored, forKey: marksKey)
        defaults.set(at, forKey: markedAtKey)
    }

    private static func followSettings(_ defaults: UserDefaults) -> [String: ConfigValue?] {
        var values: [String: ConfigValue?] = [:]
        for (key, since) in defaults.dictionary(forKey: followsKey) as? [String: Int] ?? [:]
        where Follows.parse(key) != nil {
            values.updateValue(since >= 0 ? .int(since) : nil, forKey: key)
        }
        return values
    }
}

/// The public facts derivation reads (follows-v1 §3), by TMDB id.
public struct UpdateFacts: Sendable, Equatable {
    public struct Dated: Sendable, Equatable {
        public let season: Int
        public let episode: Int
        public let date: String
        public init(season: Int, episode: Int, date: String) {
            self.season = season; self.episode = episode; self.date = date
        }
    }

    public struct Airing: Sendable, Equatable {
        public let source: String
        public let observedAt: Int64
        /// Every dated episode atlas names: previous, next and upcoming.
        public let episodes: [Dated]
        public let premiere: (season: Int, date: String)?

        public init(source: String, observedAt: Int64, episodes: [Dated], premiere: (season: Int, date: String)?) {
            self.source = source; self.observedAt = observedAt; self.episodes = episodes; self.premiere = premiere
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source == rhs.source && lhs.observedAt == rhs.observedAt && lhs.episodes == rhs.episodes
                && lhs.premiere?.season == rhs.premiere?.season && lhs.premiere?.date == rhs.premiere?.date
        }
    }

    public struct Release: Sendable, Equatable {
        public let date: String?
        public let observedAt: Int64
        public init(date: String?, observedAt: Int64) { self.date = date; self.observedAt = observedAt }
    }

    public struct Credits: Sendable, Equatable {
        public let observedAt: Int64
        public let titles: [(WireTitle, String?)]

        public init(observedAt: Int64, titles: [(WireTitle, String?)]) {
            self.observedAt = observedAt; self.titles = titles
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.observedAt == rhs.observedAt && lhs.titles.map(\.0) == rhs.titles.map(\.0)
                && lhs.titles.map(\.1) == rhs.titles.map(\.1)
        }
    }

    public var airing: [Int: Airing]
    /// §3.1's episode by series: den-core `new_episodes`' `released` (`UpdatesReconcile.released`).
    public var released: [Int: EpisodeCoord]
    public var films: [Int: Release]
    public var credits: [Int: Credits]

    public init(airing: [Int: Airing] = [:], released: [Int: EpisodeCoord] = [:], films: [Int: Release] = [:],
                credits: [Int: Credits] = [:]) {
        self.airing = airing; self.released = released; self.films = films; self.credits = credits
    }
}

/// One event of follows-v1 §2.
public struct UpdateEvent: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable { case episode, returns, release }

    public let id: String
    public let type: Kind
    public let title: WireTitle
    public let season: Int?
    public let episode: Int?
    /// A whole calendar day, `YYYY-MM-DD`; v1 events are always day-precise.
    public let date: String
    public let source: String
    public let observedAt: Int64
    public internal(set) var via: [String] = []
    public internal(set) var read = false

    init(id: String, type: Kind, title: WireTitle, season: Int? = nil, episode: Int? = nil, date: String,
         source: String, observedAt: Int64) {
        self.id = id; self.type = type; self.title = title; self.season = season; self.episode = episode
        self.date = date; self.source = source; self.observedAt = observedAt
    }
}

public struct UpdatesList: Sendable, Equatable {
    public let events: [UpdateEvent]
    public var unread: Int { events.filter { !$0.read }.count }

    /// Home's "From titles you follow" row: each title with an unread event, once, at its newest event, newest
    /// first. Opening or playing a title marks its events read (`unread(of:)`), which takes it off the row.
    public var homeRow: [UpdateEvent] {
        var listed = Set<WireTitle>()
        return events.filter { !$0.read && listed.insert($0.title).inserted }
    }

    /// The ids of `title`'s unread events: what opening or playing it marks read.
    public func unread(of title: WireTitle) -> [String] {
        events.filter { !$0.read && $0.title == title }.map(\.id)
    }
}
