import Foundation

/// Independent activity sharing scope for one `(profileId, addon)` pair (`activity-events-v1` §1).
public enum AddonActivityScope: String, Codable, Hashable, Sendable, CaseIterable {
    case player
    case library
}

/// Consent state for one scope (`player` or `library`) of one `(profileId, addon)` pair.
public struct AddonActivityScopeConsent: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var generation: UInt64
    public var enabledAt: UInt64

    public static let disabled = Self(enabled: false, generation: 0, enabledAt: 0)

    public init(enabled: Bool, generation: UInt64, enabledAt: UInt64) {
        self.enabled = enabled
        self.generation = generation
        self.enabledAt = enabledAt
    }
}

/// Per-profile, per-addon consent holding independent `player` and `library` scopes.
public struct AddonActivityConsent: Codable, Equatable, Hashable, Sendable {
    public let profileID: String
    public let addon: String
    public var player: AddonActivityScopeConsent
    public var library: AddonActivityScopeConsent

    public init(
        profileID: String,
        addon: String,
        player: AddonActivityScopeConsent = .disabled,
        library: AddonActivityScopeConsent = .disabled
    ) {
        self.profileID = profileID
        self.addon = addon
        self.player = player
        self.library = library
    }

    public func scope(_ scope: AddonActivityScope) -> AddonActivityScopeConsent {
        switch scope {
        case .player: player
        case .library: library
        }
    }

    public mutating func setScope(_ scope: AddonActivityScope, to value: AddonActivityScopeConsent) {
        switch scope {
        case .player: player = value
        case .library: library = value
        }
    }

    public func isEligible(for event: AddonActivityEvent) -> Bool {
        guard event.profileId == profileID, event.addon == addon else { return false }
        let current = scope(event.kind.scope)
        return current.enabled
            && current.generation > 0
            && event.consentGeneration == current.generation
            && event.occurredAt >= current.enabledAt
    }
}

public enum AddonActivityKind: String, Codable, Hashable, Sendable {
    case play
    case progress
    case watched
    case unwatched
    case save
    case remove

    public var scope: AddonActivityScope {
        switch self {
        case .play, .progress: .player
        case .watched, .unwatched, .save, .remove: .library
        }
    }
}

public enum AddonActivityProgressState: String, Codable, Hashable, Sendable {
    case playing
    case paused
    case stopped
}

/// Target addon's original Stremio locator; values are opaque and never normalized or guessed.
public struct AddonActivityLocator: Codable, Equatable, Hashable, Sendable {
    public let type: String
    public let contentId: String
    public let videoId: String?

    public init(type: String, contentId: String, videoId: String? = nil) {
        self.type = type
        self.contentId = contentId
        self.videoId = videoId
    }

    public static func addonContent(_ identity: AddonContentIdentity) -> Self {
        Self(type: identity.type, contentId: identity.id, videoId: nil)
    }

    public static func addonVideo(_ video: AddonVideoIdentity) -> Self {
        Self(type: video.content.type, contentId: video.content.id, videoId: video.id)
    }

    public static func tmdbMovie(imdbID: String, includeVideo: Bool) -> Self {
        Self(type: "movie", contentId: imdbID, videoId: includeVideo ? imdbID : nil)
    }

    public static func tmdbSeries(imdbID: String) -> Self {
        Self(type: "series", contentId: imdbID, videoId: nil)
    }

    public static func tmdbEpisode(imdbID: String, season: Int, episode: Int) -> Self {
        Self(type: "series", contentId: imdbID, videoId: "\(imdbID):\(season):\(episode)")
    }
}

/// Provider-neutral addon activity event (`activity-events-v1` §2).
public struct AddonActivityEvent: Codable, Equatable, Hashable, Sendable {
    public static let currentVersion = 1
    public static let maxSafeInt: UInt64 = 9_007_199_254_740_991

    public let v: Int
    public let eventId: String
    public let profileId: String
    public let addon: String
    public let kind: AddonActivityKind
    public let occurredAt: UInt64
    public let content: AddonContentIdentity
    public let video: AddonVideoIdentity?
    public let locator: AddonActivityLocator
    public let state: AddonActivityProgressState?
    public let positionMillis: UInt64?
    public let durationMillis: UInt64?
    public let consentGeneration: UInt64
    public let policyAllowed: Bool?

    public init(
        v: Int = AddonActivityEvent.currentVersion,
        eventId: String,
        profileId: String,
        addon: String,
        kind: AddonActivityKind,
        occurredAt: UInt64,
        content: AddonContentIdentity,
        video: AddonVideoIdentity? = nil,
        locator: AddonActivityLocator,
        state: AddonActivityProgressState? = nil,
        positionMillis: UInt64? = nil,
        durationMillis: UInt64? = nil,
        consentGeneration: UInt64,
        policyAllowed: Bool? = nil
    ) {
        self.v = v
        self.eventId = eventId
        self.profileId = profileId
        self.addon = addon
        self.kind = kind
        self.occurredAt = occurredAt
        self.content = content
        self.video = video
        self.locator = locator
        self.state = state
        self.positionMillis = positionMillis
        self.durationMillis = durationMillis
        self.consentGeneration = consentGeneration
        self.policyAllowed = policyAllowed
    }

    public static func isVisitorProfile(_ profileID: String) -> Bool {
        let lower = profileID.lowercased()
        return lower == "visitor" || lower.hasPrefix("visitor-") || lower.hasPrefix("visitor:")
    }

    public static func millis(fromSeconds seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let raw = (seconds * 1000.0).rounded()
        guard raw.isFinite, raw >= 0 else { return 0 }
        return min(UInt64(raw), maxSafeInt)
    }

    public static func nowMillis(date: Date = Date()) -> UInt64 {
        let raw = (date.timeIntervalSince1970 * 1000.0).rounded()
        guard raw.isFinite, raw >= 0 else { return 0 }
        return min(UInt64(raw), maxSafeInt)
    }
}

/// Normative Stremio request projection (`activity-events-v1` §4) used to verify mapping vectors.
public struct StremioActivityRequest: Equatable, Sendable {
    public let resource: String
    public let type: String
    public let id: String
    public let extra: [String: String]

    public init(resource: String, type: String, id: String, extra: [String: String]) {
        self.resource = resource
        self.type = type
        self.id = id
        self.extra = extra
    }

    public static func map(_ event: AddonActivityEvent) -> Self? {
        switch event.kind {
        case .play:
            guard let videoId = event.locator.videoId, !videoId.isEmpty,
                  let pos = event.positionMillis, let dur = event.durationMillis else { return nil }
            return Self(
                resource: "player", type: event.locator.type, id: videoId,
                extra: ["action": "start", "currentTime": String(pos), "duration": String(dur)]
            )
        case .progress:
            guard let videoId = event.locator.videoId, !videoId.isEmpty,
                  let state = event.state,
                  let pos = event.positionMillis, let dur = event.durationMillis else { return nil }
            let action = switch state {
            case .playing: "start"
            case .paused: "pause"
            case .stopped: "stop"
            }
            return Self(
                resource: "player", type: event.locator.type, id: videoId,
                extra: ["action": action, "currentTime": String(pos), "duration": String(dur)]
            )
        case .watched, .unwatched:
            var extra = ["action": event.kind.rawValue]
            if let videoId = event.locator.videoId, !videoId.isEmpty {
                extra["videoId"] = videoId
            }
            return Self(resource: "library", type: event.locator.type, id: event.locator.contentId, extra: extra)
        case .save, .remove:
            let action = event.kind == .save ? "libraryAdd" : "libraryRemove"
            return Self(
                resource: "library", type: event.locator.type, id: event.locator.contentId,
                extra: ["action": action]
            )
        }
    }
}

public extension HearthReadAddon {
    var declaredActivityScopes: Set<AddonActivityScope> {
        var scopes = Set<AddonActivityScope>()
        if resources.contains(where: { $0.name == "player" }) { scopes.insert(.player) }
        if resources.contains(where: { $0.name == "library" }) { scopes.insert(.library) }
        return scopes
    }

    func supportsActivity(scope: AddonActivityScope, type: String, locatorID: String) -> Bool {
        resources.contains { resource in
            guard resource.name == scope.rawValue else { return false }
            if !resource.types.isEmpty && !resource.types.contains(type) { return false }
            if !resource.idPrefixes.isEmpty && !resource.idPrefixes.contains(where: { locatorID.hasPrefix($0) }) {
                return false
            }
            return true
        }
    }
}
