import Foundation

/// What other devices of this library are playing, read from the positions they write. A playing
/// device writes its position over and over — the TV every 30 s, Den Web every minute — so its writes, one after
/// another, are one play. A write that comes more than `gap` after that device's previous one begins a new play.
///
/// A library belongs to one profile (profiles-v1 §2), so every play here is this profile's: another profile writes to
/// its own library, which this one never reads.
public struct RemotePlays: Equatable, Sendable {
    /// One device's current play: the stamp of its first write, and of its latest.
    public struct Play: Equatable, Sendable {
        public let device: String
        public let began: Date
        public var last: Date
        public let identifier: MediaIdentifier?
        public let season: Int?
        public let episode: Int?
        /// The latest unfinished position and its fraction, when the writer supplied them.
        public var fraction: Double?
        public var seconds: Double?
        /// False when a newer write kept the same media clock, which means the remote player is paused.
        public var moving: Bool

        public init(device: String, began: Date, last: Date, identifier: MediaIdentifier? = nil,
                    season: Int? = nil, episode: Int? = nil, fraction: Double? = nil,
                    seconds: Double? = nil, moving: Bool = true) {
            self.device = device
            self.began = began
            self.last = last
            self.identifier = identifier
            self.season = season
            self.episode = episode
            self.fraction = fraction
            self.seconds = seconds
            self.moving = moving
        }

        /// Native and shared Web/TV shells use the same bounded live window. A paused player can retain control
        /// longer without making its clock advance.
        public func isActive(now: Date = Date()) -> Bool {
            RemotePlays.isFresh(last, now: now, maximumAge: RemotePlays.liveRetention)
        }

        public func estimatedSeconds(now: Date = Date()) -> Double? {
            guard let seconds else { return nil }
            guard moving, isActive(now: now) else { return seconds }
            return seconds + max(0, now.timeIntervalSince(last))
        }
    }

    /// A position another device wrote: its writer and when.
    public struct Position: Equatable, Sendable {
        public let device: String
        public let at: Date
        public let identifier: MediaIdentifier?
        public let season: Int?
        public let episode: Int?
        public let fraction: Double?
        public let seconds: Double?
        /// Producer truth when supplied by a new client; nil for legacy rows that require clock inference.
        public let playing: Bool?

        public init(device: String, at: Date, identifier: MediaIdentifier? = nil,
                    season: Int? = nil, episode: Int? = nil, fraction: Double? = nil,
                    seconds: Double? = nil, playing: Bool? = nil) {
            self.device = device
            self.at = at
            self.identifier = identifier
            self.season = season
            self.episode = episode
            self.fraction = fraction
            self.seconds = seconds
            self.playing = playing
        }
    }

    /// Four progress intervals: a quieter stretch than that begins a new play rather than joining stale history.
    public static let gap: TimeInterval = 120
    /// Two 30-second progress intervals, the native five-second delivery debounce, and one five-second consumer
    /// pull fit inside this window. Thus one lost periodic delivery can be replaced by the next one without making
    /// clocks or transport controls disappear. This changes no producer traffic; after an ungraceful stop it can
    /// retain an apparently-live play for up to 30 seconds longer than the old 45-second window.
    public static let liveRetention: TimeInterval = 75
    /// Exact coordinates remain eligible for guarded transport after a pause. This is deliberately separate from
    /// `gap`: it must not join distinct plays or make RemotePlayPause treat a quiet player as actively playing.
    public static let controlRetention: TimeInterval = 10 * 60
    /// Library HLC readers tolerate an ordinary clock lead but reject timestamps beyond this bound.
    public static let futureTolerance: TimeInterval = 24 * 60 * 60

    /// Each device's current play, by device id.
    public private(set) var plays: [String: Play] = [:]

    public init() {}

    /// Fold in positions read from the log, in any order. An older write than one already folded says nothing new.
    public mutating func saw(_ positions: [Position]) {
        for position in positions.sorted(by: { $0.at < $1.at }) {
            if let play = plays[position.device], position.at <= play.last { continue }
            if var play = plays[position.device], play.identifier == position.identifier,
               play.season == position.season, play.episode == position.episode,
               position.at.timeIntervalSince(play.last) <= Self.gap {
                play.moving = position.playing ?? position.seconds.map { seconds in
                    play.seconds.map { $0 != seconds } ?? true
                } ?? false
                play.last = position.at
                play.fraction = position.fraction
                play.seconds = position.seconds
                plays[position.device] = play
            } else {
                plays[position.device] = Play(
                    device: position.device, began: position.at, last: position.at,
                    identifier: position.identifier, season: position.season, episode: position.episode,
                    fraction: position.fraction, seconds: position.seconds,
                    moving: position.playing ?? (position.seconds != nil)
                )
            }
        }
    }

    /// Live, exact-coordinate plays at one instant. Malformed movie/episode coordinates fail closed.
    public func exactPlays(now: Date = Date()) -> [Play] {
        exactPlays(now: now, maximumAge: Self.liveRetention)
    }

    /// Recent exact coordinates eligible for a listening-routed, receiver-coordinate-guarded transport command.
    public func exactControlPlays(now: Date = Date()) -> [Play] {
        exactPlays(now: now, maximumAge: Self.controlRetention)
    }

    private func exactPlays(now: Date, maximumAge: TimeInterval) -> [Play] {
        plays.values.filter { play in
            guard Self.isFresh(play.last, now: now, maximumAge: maximumAge),
                  let identifier = play.identifier else { return false }
            switch identifier.mediaType {
            case .movie: return play.season == nil && play.episode == nil
            case .tv: return play.season.map { $0 >= 0 } == true && play.episode.map { $0 > 0 } == true
            case .person: return false
            }
        }.sorted { ($0.last, $0.device) > ($1.last, $1.device) }
    }

    public static func isFresh(_ timestamp: Date, now: Date, maximumAge: TimeInterval) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        guard age >= -Self.futureTolerance else { return false }
        return max(0, age) <= maximumAge
    }
}

/// Whether a player should pause because the same profile started playing the same title on another device after it
/// started: a handoff. Another title playing elsewhere leaves this player alone, so one profile can watch different
/// things on two devices. Each play pauses it once: resumed here, the player keeps playing while that play goes on.
public struct RemotePlayPause: Sendable {
    /// This device's id: its own writes never pause it.
    public let device: String
    /// When this player's play started.
    public let since: Date
    /// What this player plays: the movie, or the series of an episode. Nil, or a remote play that names no title,
    /// pauses for any newer play, as an older writer gives nothing to compare.
    public let identifier: MediaIdentifier?
    private var answered: Set<String> = []

    public init(device: String, since: Date, identifier: MediaIdentifier? = nil) {
        self.device = device
        self.since = since
        self.identifier = identifier
    }

    /// The play to pause for now, if one of the same title began after this play did and is still writing at `now`.
    public mutating func next(_ remote: RemotePlays, now: Date) -> RemotePlays.Play? {
        let newer = remote.plays.values.filter { play in
            play.device != device && play.began > since && play.moving
                && (identifier == nil || play.identifier == nil || play.identifier == identifier)
                && RemotePlays.isFresh(play.last, now: now, maximumAge: RemotePlays.liveRetention)
                && !answered.contains(Self.key(play))
        }
        guard let play = newer.max(by: { $0.began < $1.began }) else { return nil }
        for play in newer { answered.insert(Self.key(play)) }
        return play
    }

    private static func key(_ play: RemotePlays.Play) -> String {
        "\(play.device)@\(play.began.timeIntervalSince1970)"
    }
}
