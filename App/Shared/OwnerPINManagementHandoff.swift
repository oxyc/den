import Foundation

/// Public, non-secret route to the primary Owner PIN administration surface.
enum OwnerPINManagementHandoff {
    // `content` is mounted for both legacy and profile households. The nested PIN-input ids differ by topology
    // and are not present until the disclosure is opened, so they are not stable public handoff targets.
    static let section = "content"
    static var url: URL? { DenWeb.settings(section) }
}

/// Public, non-secret route to Den Web's guest administration surface.
enum GuestManagementHandoff {
    static let section = "sharing"
    static var url: URL? { DenWeb.settings(section) }
}

/// Public, non-secret routes to Den Web's household credential administration surfaces.
///
/// Metadata credentials belong to the paired household and already feed mobile discovery through den-edge.
/// Cloudflare Access here configures Apple TV away-from-home access; it does not replace this installed app's
/// bundled token. Keeping those two facts in the presentation copy prevents a handoff from inventing sync.
enum HouseholdCredentialManagementHandoff {
    static let metadataSection = "connections"
    static let appleTVAccessSection = "advanced"
    static var metadataURL: URL? { DenWeb.settings(metadataSection) }
    static var appleTVAccessURL: URL? { DenWeb.settings(appleTVAccessSection) }
}

/// Public, non-secret route to the Owner activity library's tracker administration surface.
///
/// A persistent Owner on native TV has no profile-scoped tracker transport. Den Web opens that exact Owner activity
/// library alongside the household control log, so this handoff is honest without carrying a library key, profile id,
/// credential or account identity in the URL.
enum TrackerManagementHandoff {
    static let section = "connections"
    static var url: URL? { DenWeb.settings(section) }
}
