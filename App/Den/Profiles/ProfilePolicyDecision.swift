import DenKit
import DenLibraryClient
import Foundation
import UIKit

/// One effective policy answer tied to the profile generation that asked for it. Detail keeps this answer for all
/// of its action UI and trailer paths; a profile switch invalidates it even when the underlying request ignores
/// cancellation.
@MainActor
struct ProfilePolicyDecision {
    let subject: MediaIdentifier
    let blocked: Bool
    private let fence: ProfileRuntimeFence
    private weak var library: LibraryModel?
    private let presentationLease: LibraryModel.PresentationLease?
    private let isProviderCurrent: @MainActor () -> Bool

    init(subject: MediaIdentifier, blocked: Bool, fence: ProfileRuntimeFence,
         library: LibraryModel? = nil, presentationLease: LibraryModel.PresentationLease? = nil,
         isProviderCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.subject = subject
        self.blocked = blocked
        self.fence = fence
        self.library = library
        self.presentationLease = presentationLease
        self.isProviderCurrent = isProviderCurrent
    }

    var isCurrent: Bool {
        guard fence.isCurrent, isProviderCurrent() else { return false }
        guard let presentationLease else { return true }
        return library?.permitsPresentation(presentationLease, for: subject) == true
    }
    var allows: Bool { isCurrent && !blocked }
    /// Still this profile's answer, but the add-on set it was made under has since changed.
    var providerChanged: Bool { fence.isCurrent && !isProviderCurrent() }

    @discardableResult
    func commit(_ apply: () -> Void) -> Bool {
        guard isCurrent else { return false }
        return fence.commit(apply)
    }

    /// Carry this exact profile generation across an asynchronous resolution. The result is discarded if the
    /// viewer switches while the operation is suspended, so callers cannot accidentally consume old-profile
    /// sources or readiness as input to a new-profile side effect.
    func resolved<Value>(_ operation: () async -> Value) async -> Value? {
        guard allows else { return nil }
        let value = await operation()
        return allows ? value : nil
    }
}

enum ProfileExternalOpenResult: Equatable {
    case opened
    case failed
    case stale
}

/// Keep the generation check adjacent to the external side effect. Neither Detail nor assistant playback may
/// resolve under one profile and hand a URL to another app after the viewer has switched.
@MainActor
enum ProfileExternalURL {
    static func open(_ url: URL, decision: ProfilePolicyDecision,
                     using opener: (URL) async -> Bool = { await UIApplication.shared.open($0) }) async
        -> ProfileExternalOpenResult {
        guard decision.allows else { return .stale }
        return await opener(url) ? .opened : .failed
    }
}
