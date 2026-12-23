import Foundation

/// Known remote feature flags (kill-switches). Strings so den-edge can add more
/// without a client release; the client reads with a local default.
public enum Feature {
    public static let addonModule = "addonModule"
    /// Profile UI/runtime activation stays opt-in while the household split and wire-5 contract are unfinished.
    public static let profiles = "profiles"
}

/// A launch-time notice banner (maintenance, deprecation).
public struct ConfigNotice: Equatable, Sendable {
    public let message: String
    public let level: String      // "info" | "warning"
    public init(message: String, level: String) {
        self.message = message
        self.level = level
    }
}

/// Update gate outcome.
public enum UpdateRequirement: Equatable, Sendable {
    case none       // up to date
    case soft       // an update is recommended (nudge)
    case hard       // below min supported — block until updated
}

/// Remote configuration fetched at launch: kill-switches + the update gate + an
/// optional notice. Fetch failures degrade to `.permissiveDefault` (never block launch).
public struct RemoteConfig: Equatable, Sendable {
    public let minSupportedVersion: SemanticVersion
    public let recommendedVersion: SemanticVersion?
    public let features: [String: Bool]
    public let notice: ConfigNotice?
    public init(minSupportedVersion: SemanticVersion, recommendedVersion: SemanticVersion?,
                features: [String: Bool], notice: ConfigNotice?) {
        self.minSupportedVersion = minSupportedVersion
        self.recommendedVersion = recommendedVersion
        self.features = features
        self.notice = notice
    }

    /// Used when the fetch fails: nothing disabled, no gate — the app stays usable.
    public static let permissiveDefault = RemoteConfig(
        minSupportedVersion: SemanticVersion(0, 0, 0), recommendedVersion: nil,
        features: [:], notice: nil)

    /// A flag's value, or the client's local default when den-edge doesn't specify it.
    public func isEnabled(_ feature: String, default fallback: Bool) -> Bool {
        features[feature] ?? fallback
    }

    /// Whether the running `current` version must/should update.
    public func updateRequirement(current: SemanticVersion) -> UpdateRequirement {
        if current < minSupportedVersion { return .hard }
        if let recommended = recommendedVersion, current < recommended { return .soft }
        return .none
    }
}
