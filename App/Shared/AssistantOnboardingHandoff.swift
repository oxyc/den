import DenKit
import Foundation

/// Public, non-secret handoff to the one assistant administration surface shared by every capable host.
enum AssistantOnboardingHandoff {
    static let section = "assistants"
    static var url: URL? { DenWeb.settings(section) }
}

/// Public, non-secret link to a title's page on Den Web, where per-title Kid exceptions are managed.
enum KidTitleApprovalManagementHandoff {
    static func url(for title: MediaIdentifier, origin: URL? = DenWeb.origin) -> URL? {
        precondition(title.mediaType == .movie || title.mediaType == .tv)
        return DenWeb.page("\(title.mediaType.rawValue)/\(title.id.rawValue)", origin: origin)
    }
}
