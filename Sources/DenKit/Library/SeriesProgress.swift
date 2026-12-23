import Foundation

/// A season/episode coordinate.
public struct EpisodeCoord: Equatable, Hashable, Sendable {
    public let season: Int
    public let episode: Int
    public init(season: Int, episode: Int) {
        self.season = season
        self.episode = episode
    }

    /// The "S1 E2" label for an episode, as the iPhone player and its status surfaces write it.
    public var label: String { Self.label(season: season, episode: episode) }

    public static func label(season: Int, episode: Int) -> String { "S\(season) E\(episode)" }
}

/// How much of a series has been watched (V2-34).
public struct SeriesWatchState: Equatable, Sendable {
    public let watchedCount: Int
    public let totalCount: Int
    /// The first unwatched episode in order (Specials last), or nil if complete.
    public let nextUp: EpisodeCoord?
    public var isComplete: Bool { totalCount > 0 && watchedCount >= totalCount }

    public init(watchedCount: Int, totalCount: Int, nextUp: EpisodeCoord?) {
        self.watchedCount = watchedCount
        self.totalCount = totalCount
        self.nextUp = nextUp
    }
}

/// An episode + how far it's watched (0…1).
public struct EpisodeProgress: Equatable, Sendable {
    public let coord: EpisodeCoord
    public let fraction: Double
    public init(coord: EpisodeCoord, fraction: Double) {
        self.coord = coord
        self.fraction = fraction
    }
}

/// Why we're sending the viewer to this episode (drives the action label).
public enum ContinueKind: Equatable, Sendable {
    case resume   // mid-episode → "Continue Watching"
    case next     // finished the last one → "Play Next · SxEy"
    case start    // nothing watched / a finished-finale rewatch → "Play · SxEy"
}

/// The episode after another, and whether it has aired.
///
/// Reported separately because "nothing listed after this" and "listed but not out yet" are different answers:
/// the first means the series is finished until it is renewed, the second that it is merely waiting for a date.
public struct NextEpisode: Equatable, Sendable {
    public let episode: EpisodeCoord?
    public let aired: Bool
    public init(episode: EpisodeCoord?, aired: Bool) {
        self.episode = episode
        self.aired = aired
    }
}

/// The "Continue" destination for a series (V2-40).
public struct ContinueTarget: Equatable, Sendable {
    public let episode: EpisodeCoord
    public let resumeFraction: Double
    public let kind: ContinueKind

    public init(episode: EpisodeCoord, resumeFraction: Double, kind: ContinueKind = .start) {
        self.episode = episode
        self.resumeFraction = resumeFraction
        self.kind = kind
    }

    /// The action label for this target: Continue / Play Next · SxEy / Play · SxEy.
    public var label: String {
        let coord = "S\(episode.season) · E\(episode.episode)"
        switch kind {
        case .resume: return "Continue Watching"
        case .next: return "Play Next · \(coord)"
        case .start: return "Play · \(coord)"
        }
    }
}

/// How far a series has got, what comes next, and where Continue should go.
///
/// The rules themselves live in the shared policy (den-core `series.rs`), not here: Den Web answers the same
/// questions, and answering them twice is how the two came to disagree about whether a Special counts as the
/// next episode. This is the Swift face of that policy — the shapes and the call sites are unchanged, so the
/// existing tests over them now check this client against the policy rather than against a second copy of it.
public enum SeriesProgress {
    private struct LayoutKey: Hashable {
        struct SeasonKey: Hashable {
            let season: Int
            let episodes: Int
        }

        let seasons: [SeasonKey]
        let lastAired: EpisodeCoord?

        init(_ seasons: [Season], _ lastAired: EpisodeCoord?) {
            self.seasons = seasons.map { SeasonKey(season: $0.seasonNumber, episodes: $0.episodeCount) }
            self.lastAired = lastAired
        }
    }

    private struct StateKey: Hashable {
        let layout: LayoutKey
        let watched: [EpisodeCoord]
    }

    private struct AfterKey: Hashable {
        let layout: LayoutKey
        let episode: EpisodeCoord
    }

    #if DEBUG
    struct CacheSizes {
        let aired: Int
        let states: Int
        let after: Int
    }
    #endif

    /// The policy is pure, but SwiftUI can ask the same display question several times in one render and can
    /// re-evaluate a covered screen when unrelated observable state moves. Keep answers by their complete input:
    /// a changed layout/watch set misses, while a playback tick for another title is free.
    private final class PolicyCache: @unchecked Sendable {
        private let lock = NSLock()
        private var aired: [LayoutKey: [EpisodeCoord]] = [:]
        private var states: [StateKey: SeriesWatchState] = [:]
        private var after: [AfterKey: NextEpisode] = [:]
        #if DEBUG
        private var misses: [String: Int] = [:]
        #endif

        // Both take the dictionary by key path so it is only ever loaded or mutated while the lock is held. Passing
        // the dictionary itself loaded it at the call site, before the lock, racing a concurrent `store`.
        private func read<Key: Hashable, Value>(_ key: Key, from values: KeyPath<PolicyCache, [Key: Value]>) -> Value? {
            lock.lock()
            defer { lock.unlock() }
            return self[keyPath: values][key]
        }

        private func store<Key: Hashable, Value>(_ value: Value, for key: Key,
                                                 in values: ReferenceWritableKeyPath<PolicyCache, [Key: Value]>,
                                                 op: String) {
            lock.lock()
            // Series layouts are a bounded working set in practice. This cap prevents a long-lived process that
            // browses thousands of distinct titles from turning a display optimisation into retained history.
            if self[keyPath: values].count >= 512 { self[keyPath: values].removeAll(keepingCapacity: true) }
            self[keyPath: values][key] = value
            #if DEBUG
            misses[op, default: 0] += 1
            #endif
            lock.unlock()
        }

        func aired(_ key: LayoutKey, compute: () -> [EpisodeCoord]?) -> [EpisodeCoord]? {
            if let value = read(key, from: \.aired) { return value }
            guard let value = compute() else { return nil }
            store(value, for: key, in: \.aired, op: "aired_episodes")
            return value
        }

        func state(_ key: StateKey, compute: () -> SeriesWatchState?) -> SeriesWatchState? {
            if let value = read(key, from: \.states) { return value }
            guard let value = compute() else { return nil }
            store(value, for: key, in: \.states, op: "series_state")
            return value
        }

        func episodeAfter(_ key: AfterKey, compute: () -> NextEpisode?) -> NextEpisode? {
            if let value = read(key, from: \.after) { return value }
            guard let value = compute() else { return nil }
            store(value, for: key, in: \.after, op: "episode_after")
            return value
        }

        #if DEBUG
        func reset() {
            lock.lock()
            aired.removeAll(); states.removeAll(); after.removeAll(); misses.removeAll()
            lock.unlock()
        }

        func missCounts() -> [String: Int] {
            lock.lock()
            defer { lock.unlock() }
            return misses
        }

        func sizes() -> CacheSizes {
            lock.lock()
            defer { lock.unlock() }
            return CacheSizes(aired: aired.count, states: states.count, after: after.count)
        }
        #endif
    }

    private static let policyCache = PolicyCache()

    #if DEBUG
    static func resetPolicyCacheForTesting() { policyCache.reset() }
    static func policyCacheMissesForTesting() -> [String: Int] { policyCache.missCounts() }
    static func policyCacheSizesForTesting() -> CacheSizes { policyCache.sizes() }
    #endif

    /// One stable 0...1 timeline for a series header. A partially watched episode contributes only its
    /// partial share of the series; it must not replace the series fraction with the episode's own fraction.
    /// Otherwise a show can appear 80% complete while resuming an episode, then jump backwards when that
    /// episode finishes and the UI changes back to `watched / total`.
    public static func timelineFraction(state: SeriesWatchState, currentEpisodeFraction: Double = 0) -> Double {
        guard state.totalCount > 0 else { return 0 }
        let partial = min(1, max(0, currentEpisodeFraction))
        return min(1, (Double(state.watchedCount) + partial) / Double(state.totalCount))
    }

    /// Roll a series' watch state up from its seasons + a per-episode "watched" predicate.
    ///
    /// The predicate stays here because a closure cannot cross the boundary: the aired episodes come back from
    /// the policy, this evaluates the predicate over them, and the set goes back for the count.
    public static func state(seasons: [Season], lastAired: EpisodeCoord? = nil,
                             isWatched: (_ season: Int, _ episode: Int) -> Bool) -> SeriesWatchState {
        guard let episodes = answeredAiredEpisodes(seasons: seasons, lastAired: lastAired) else {
            // Refusal is not an authoritative empty layout. Keep the old conservative answer for this render,
            // but do not put either it or a derived state in a success cache; the next identical read retries.
            return SeriesWatchState(watchedCount: 0, totalCount: 0, nextUp: nil)
        }
        let watched = episodes.filter { isWatched($0.season, $0.episode) }
        let key = StateKey(layout: LayoutKey(seasons, lastAired), watched: watched)
        return policyCache.state(key) {
            struct Answer: Decodable {
                let watched: Int
                let total: Int
                let nextUp: Coord?
                let complete: Bool
            }
            guard let answer: Answer = ask([
                "op": .string("series_state"), "seasons": value(seasons), "last_aired": value(lastAired),
                "watched": .array(watched.map(Self.value)),
            ]) else { return nil }
            return SeriesWatchState(watchedCount: answer.watched, totalCount: answer.total,
                                    nextUp: answer.nextUp?.coord)
        } ?? SeriesWatchState(watchedCount: watched.count, totalCount: episodes.count,
                             nextUp: episodes.first { !watched.contains($0) })
    }

    /// The episodes that make up "the series so far", in order: regular seasons only (Specials are extras, not
    /// the show) and nothing after `lastAired`. A nil `lastAired` means unknown, so every listed regular
    /// episode counts.
    public static func airedEpisodes(seasons: [Season], lastAired: EpisodeCoord?) -> [EpisodeCoord] {
        answeredAiredEpisodes(seasons: seasons, lastAired: lastAired) ?? []
    }

    private static func answeredAiredEpisodes(seasons: [Season], lastAired: EpisodeCoord?) -> [EpisodeCoord]? {
        policyCache.aired(LayoutKey(seasons, lastAired)) {
            let answer: [Coord]? = ask([
                "op": .string("aired_episodes"), "seasons": value(seasons), "last_aired": value(lastAired),
            ])
            return answer?.map(\.coord)
        }
    }

    /// The aired episodes of ONE season — what a season-level action (marking the open season watched) acts on.
    ///
    /// A Specials tab yields nothing, and that is the point rather than an omission: season 0 is excluded from
    /// every count the app shows, so marking it would write episode rows that no readout can ever reflect.
    public static func airedEpisodes(seasons: [Season], lastAired: EpisodeCoord?,
                                     inSeason season: Int) -> [EpisodeCoord] {
        airedEpisodes(seasons: seasons, lastAired: lastAired).filter { $0.season == season }
    }

    /// The first episode of the series (first non-empty regular season, E1).
    public static func firstEpisode(in seasons: [Season]) -> EpisodeCoord? {
        airedEpisodes(seasons: seasons, lastAired: nil).first
    }

    /// The episode immediately after `coord` (next within the season, else the next season's E1), and whether
    /// it has aired. A nil `lastAired` means unknown, so whatever is listed counts as aired.
    public static func episode(after coord: EpisodeCoord, in seasons: [Season],
                               lastAired: EpisodeCoord? = nil) -> NextEpisode {
        let key = AfterKey(layout: LayoutKey(seasons, lastAired), episode: coord)
        return policyCache.episodeAfter(key) {
        struct Answer: Decodable {
            let next: Coord?
            let aired: Bool
        }
        guard let answer: Answer = ask([
            "op": .string("episode_after"), "seasons": value(seasons), "last_aired": value(lastAired),
            "at": value(coord),
        ]) else { return nil }
        return NextEpisode(episode: answer.next?.coord, aired: answer.aired)
        } ?? NextEpisode(episode: nil, aired: false)
    }

    // MARK: - The boundary

    struct Coord: Decodable {
        let season: Int
        let episode: Int
        var coord: EpisodeCoord { EpisodeCoord(season: season, episode: episode) }
    }

    private static func value(_ seasons: [Season]) -> JSONValue {
        .array(seasons.map {
            .object(["season": .number(Double($0.seasonNumber)), "episodes": .number(Double($0.episodeCount))])
        })
    }

    private static func value(_ coord: EpisodeCoord?) -> JSONValue {
        guard let coord else { return .null }
        return .object(["season": .number(Double(coord.season)), "episode": .number(Double(coord.episode))])
    }

    /// Ask the policy, or say so and answer nil. A layout question that cannot be answered must not quietly
    /// read as "nothing aired" — that would show a started series as 0 of 0 and offer it no next episode.
    private static func ask<T: Decodable>(_ request: [String: JSONValue]) -> T? {
        do {
            return try SyncCore.call(request)
        } catch {
            DenLog.shared.error(.library, "series policy refused: \(DenLog.errorClass(error))")
            return nil
        }
    }
}
