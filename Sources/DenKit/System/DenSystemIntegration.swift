#if os(iOS)
import ActivityKit
import AppIntents
import Foundation

public struct DenWidgetSnapshot: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable {
        public let title: String
        public let subtitle: String
        public let url: URL
        public let progress: Double?
        public init(title: String, subtitle: String, url: URL, progress: Double?) {
            self.title = title
            self.subtitle = subtitle
            self.url = url
            self.progress = progress
        }
    }
    public let items: [Item]
    public let updatedAt: Date
    /// Presentation hint copied from the active profile; extensions never sync preferences independently.
    public let interfaceLanguage: String?
    public init(items: [Item], updatedAt: Date = .now, interfaceLanguage: String? = nil) {
        self.items = items
        self.updatedAt = updatedAt
        self.interfaceLanguage = interfaceLanguage
    }
}

/// Display-only state shared with WidgetKit. Household credentials and playback URLs never cross the
/// app-extension boundary.
public struct DenRemotePlaybackAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        /// A command this phone sent that the TV has not answered yet.
        public struct Pending: Codable, Hashable, Sendable {
            /// The transport asked for, which the card's button shows; its clock stays still until the TV confirms.
            public let playing: Bool
            /// When the app stops waiting. The card goes stale here, so a suspended app cannot leave it pending.
            public let until: Date

            public init(playing: Bool, until: Date) {
                self.playing = playing
                self.until = until
            }
        }

        public let title: String
        public let episode: String?
        public let targetName: String
        public let fraction: Double?
        public let elapsedSeconds: Double?
        public let durationSeconds: Double?
        /// Only a play the TV itself reported: never a pending or unanswered command.
        public let isPlaying: Bool
        public let observedAt: Date
        public let interfaceLanguage: String?
        public let pending: Pending?
        /// Shown in place of the target line while a command is pending or went unanswered, already localized.
        public let notice: String?
        /// Replaces `notice` once the card is stale: the app was suspended before it could show the TV's answer.
        public let staleNotice: String?

        public init(title: String, episode: String?, targetName: String, fraction: Double?,
                    elapsedSeconds: Double?, durationSeconds: Double?, isPlaying: Bool,
                    observedAt: Date, interfaceLanguage: String? = nil, pending: Pending? = nil,
                    notice: String? = nil, staleNotice: String? = nil) {
            self.title = title
            self.episode = episode
            self.targetName = targetName
            self.fraction = fraction
            self.elapsedSeconds = elapsedSeconds
            self.durationSeconds = durationSeconds
            self.isPlaying = isPlaying
            self.observedAt = observedAt
            self.interfaceLanguage = interfaceLanguage
            self.pending = pending
            self.notice = notice
            self.staleNotice = staleNotice
        }

        /// The transport the play/pause button shows: the request while it is pending, else the TV's report.
        public var shownPlaying: Bool { pending?.playing ?? isPlaying }

        public func notice(isStale: Bool) -> String? {
            isStale ? staleNotice ?? notice : notice
        }

        public var displayProgress: Double? {
            fraction.map { min(max($0, 0), 1) }
        }

        public var estimatedRemainingSeconds: Double? {
            guard let durationSeconds, durationSeconds > 0 else { return nil }
            let elapsed = estimatedElapsedSeconds ?? 0
            return max(0, durationSeconds - elapsed)
        }

        public var estimatedElapsedSeconds: Double? {
            guard let elapsedSeconds else { return nil }
            return max(0, elapsedSeconds + (isPlaying ? Date().timeIntervalSince(observedAt) : 0))
        }

        /// The media clock expressed as wall-clock dates, which lets ActivityKit animate its timer and progress
        /// without waking the app every second. Paused playback must keep using the scalar values above.
        public var playbackInterval: ClosedRange<Date>? {
            guard let elapsedSeconds, let durationSeconds, durationSeconds > 0 else { return nil }
            let start = observedAt.addingTimeInterval(-max(0, elapsedSeconds))
            return start...start.addingTimeInterval(durationSeconds)
        }

        /// What the card's remaining-time slot shows.
        public enum RemainingTime: Equatable, Sendable {
            /// A countdown ActivityKit runs on its own until `ends`.
            case countdown(ends: Date)
            /// A clock that stands still: paused, or a command the TV has not confirmed.
            case fixed(seconds: Double)
            /// No time worth showing.
            case unknown
        }

        /// A playing card's clock is known only until the title it was written for ends. Past that the TV has moved
        /// on (the next episode, the menu) and a card iOS kept the suspended app from updating cannot know where
        /// to, so it shows no time rather than a countdown stuck at 0:00. The card goes stale at that end
        /// (`staleDate`), which redraws it.
        public func remainingTime(now: Date) -> RemainingTime {
            if isPlaying, let interval = playbackInterval {
                return now < interval.upperBound ? .countdown(ends: interval.upperBound) : .unknown
            }
            if let remaining = estimatedRemainingSeconds { return .fixed(seconds: remaining) }
            return .unknown
        }
    }

    public let playbackID: String
    public init(playbackID: String) { self.playbackID = playbackID }
}

public enum DenSystemCommand: Sendable {
    case setRemotePlayback(playing: Bool)
    case skipRemoteBackward
    case skipRemoteForward
    case openRemote
    case search(String)
    case playTitle(String, target: String?)
    case addToWatchlist(String)
}

/// App Intents execute in Den's process. This bridge deliberately carries only an action; the app resolves the
/// current exact playback receipt and applies all the same freshness/authority checks as its visible remote.
@MainActor
public enum DenSystemCommandCenter {
    public static var handler: (@MainActor @Sendable (DenSystemCommand) async -> Bool)?

    public static func perform(_ command: DenSystemCommand) async -> Bool {
        guard let handler else { return false }
        return await handler(command)
    }
}

/// Carries the action the card showed (Pause on a playing card, Play on a paused one) rather than a toggle: the app
/// may wake with a receipt that predates the TV's last pause or play, and resolving a toggle against it sends the
/// same action twice.
public struct SetDenRemotePlaybackIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Play or pause Den"
    public static let description = IntentDescription("Play or pause the title currently playing on a linked Den TV.")
    @Parameter(title: "Play") public var play: Bool
    public init() { play = true }
    public init(play: Bool) { self.play = play }
    public func perform() async throws -> some IntentResult {
        let handled = await DenSystemCommandCenter.perform(.setRemotePlayback(playing: play))
        return .result(value: handled)
    }
}

public struct SkipDenRemotePlaybackIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Skip on Den"
    @Parameter(title: "Seconds") public var seconds: Int
    public init() { seconds = 10 }
    public init(seconds: Int) { self.seconds = seconds }
    public func perform() async throws -> some IntentResult {
        let command: DenSystemCommand = seconds < 0 ? .skipRemoteBackward : .skipRemoteForward
        let handled = await DenSystemCommandCenter.perform(command)
        return .result(value: handled)
    }
}

public struct OpenDenRemoteIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open Den Remote"
    public static let description = IntentDescription("Open controls for the title playing on a linked Den TV.")
    public static let openAppWhenRun = true
    public init() {}
    public func perform() async throws -> some IntentResult {
        _ = await DenSystemCommandCenter.perform(.openRemote)
        return .result()
    }
}

public struct SearchDenMobileIntent: AppIntent {
    public static let title: LocalizedStringResource = "Search Den"
    public static let description = IntentDescription("Search movies, series, and people in Den.")
    public static let openAppWhenRun = true
    @Parameter(title: "Query") public var query: String
    public init() { query = "" }
    public init(query: String) { self.query = query }
    public func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let handled = await DenSystemCommandCenter.perform(.search(query))
        return .result(value: handled)
    }
}

public struct PlayDenMobileIntent: AppIntent {
    public static let title: LocalizedStringResource = "Play in Den"
    public static let description = IntentDescription("Play a movie in Den, optionally on a named linked TV.")
    public static let openAppWhenRun = true
    @Parameter(title: "Title") public var title: String
    @Parameter(title: "TV name") public var target: String?
    public init() { title = ""; target = nil }
    public init(title: String, target: String? = nil) { self.title = title; self.target = target }
    public func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let handled = await DenSystemCommandCenter.perform(.playTitle(title, target: target))
        return .result(value: handled)
    }
}

public struct AddDenWatchlistIntent: AppIntent {
    public static let title: LocalizedStringResource = "Add to Den Watchlist"
    public static let openAppWhenRun = true
    @Parameter(title: "Title") public var title: String
    public init() { title = "" }
    public init(title: String) { self.title = title }
    public func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let handled = await DenSystemCommandCenter.perform(.addToWatchlist(title))
        return .result(value: handled)
    }
}

public struct DenAppShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: OpenDenRemoteIntent(), phrases: [
            "Open the remote in \(.applicationName)",
            "Control my TV with \(.applicationName)",
        ], shortTitle: "Den Remote", systemImageName: "play.tv")
        AppShortcut(intent: SearchDenMobileIntent(), phrases: [
            "Search with \(.applicationName)",
            "Find something in \(.applicationName)",
        ], shortTitle: "Search Den", systemImageName: "magnifyingglass")
        AppShortcut(intent: PlayDenMobileIntent(), phrases: [
            "Play something in \(.applicationName)",
            "Play on my TV with \(.applicationName)",
        ], shortTitle: "Play in Den", systemImageName: "play.fill")
        AppShortcut(intent: AddDenWatchlistIntent(), phrases: [
            "Add to my \(.applicationName) watchlist",
        ], shortTitle: "Add to Watchlist", systemImageName: "bookmark")
    }
}
#endif
