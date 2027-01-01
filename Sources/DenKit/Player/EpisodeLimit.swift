import Foundation

/// "Two episodes, then stop" for a Kid profile on the TV: how many episodes one sitting has finished, and whether
/// another may start. Both the setting and the sitting live in that profile's own defaults on this device, so closing
/// the app changes nothing and nothing of it is synced.
public struct EpisodeLimit {
    public static let episodes = 2
    /// A sitting ends once nothing has played for this long.
    public static let sittingGap: TimeInterval = 2 * 60 * 60
    /// The on/off setting, on while unset.
    public static let settingKey = "den.episodeLimit"
    static let sittingKey = "den.episodeLimit.sitting"

    private struct Sitting: Codable {
        var finished = 0
        var allowed = EpisodeLimit.episodes
        var lastPlayed: Date
        /// The play that finished each episode.
        var plays: [String: UUID] = [:]
    }

    private let defaults: UserDefaults

    public init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var isOn: Bool { defaults.object(forKey: Self.settingKey) as? Bool ?? true }

    /// Whether a play is an episode of a series, which is all the limit counts and stops: a film, a trailer (which
    /// names no title) and a live channel are not.
    public static func isEpisode(_ title: MediaIdentifier?, addon: AddonVideoIdentity?, isLive: Bool) -> Bool {
        if let title { return title.mediaType == .tv }
        guard let addon, !isLive else { return false }
        return ["series", "tv"].contains(addon.content.type)
    }

    /// Whether this sitting has had its episodes, so the next one may not start.
    public func isReached(now: Date = Date()) -> Bool {
        guard isOn, let sitting = sitting(at: now) else { return false }
        return sitting.finished >= sitting.allowed
    }

    /// Something is playing, a film included: the sitting goes on.
    public func played(now: Date = Date()) {
        guard isOn else { return }
        var sitting = sitting(at: now) ?? Sitting(lastPlayed: now)
        sitting.lastPlayed = now
        save(sitting)
    }

    /// A play has reached the end of its episode, by the rule that marks it watched. One play counts an episode once
    /// however it skips around in it, and so does a later play that only picked it up again (`resumed`); watching the
    /// episode again from its start counts again.
    public func finished(_ episode: String, play: UUID, resumed: Bool, now: Date = Date()) {
        guard isOn else { return }
        var sitting = sitting(at: now) ?? Sitting(lastPlayed: now)
        if let counted = sitting.plays[episode], resumed || counted == play { return }
        sitting.plays[episode] = play
        sitting.finished += 1
        sitting.lastPlayed = now
        save(sitting)
    }

    /// The Owner allowed as many episodes again.
    public func allowMore(now: Date = Date()) {
        guard var sitting = sitting(at: now) else { return }
        sitting.allowed = sitting.finished + Self.episodes
        save(sitting)
    }

    /// The sitting still going on at `now`. The gap is measured either way, so a clock that was once ahead can't hold
    /// the limit until it is caught up with.
    private func sitting(at now: Date) -> Sitting? {
        guard let data = defaults.data(forKey: Self.sittingKey),
              let sitting = try? JSONDecoder().decode(Sitting.self, from: data),
              abs(now.timeIntervalSince(sitting.lastPlayed)) < Self.sittingGap else { return nil }
        return sitting
    }

    private func save(_ sitting: Sitting) {
        defaults.set(try? JSONEncoder().encode(sitting), forKey: Self.sittingKey)
    }
}
