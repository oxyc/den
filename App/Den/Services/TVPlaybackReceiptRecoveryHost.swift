import DenKit
import Observation

/// Owns the tvOS receipt notice independently from the receipt's durable drain. Profile/runtime replacement
/// activates a new presentation authority synchronously; work admitted by an older authority can then neither
/// start late nor publish any state over the replacement notice.
@MainActor
@Observable
final class TVPlaybackReceiptRecoveryHost {
    struct Attempt: Equatable {
        fileprivate let authority: String
        fileprivate let generation: UInt64
    }

    private var authority: String?
    private(set) var state: PlaybackReceiptRecoveryState = .idle
    private(set) var noticeGeneration: UInt64 = 0

    /// Retires both a visible terminal notice and any attempt admitted by the previous profile/runtime authority.
    func activate(authority newAuthority: String) {
        guard authority != newAuthority else { return }
        authority = newAuthority
        noticeGeneration &+= 1
        state = .idle
    }

    /// A delayed old runtime is refused instead of being allowed to reactivate its presentation authority.
    func begin(authority expectedAuthority: String) -> Attempt? {
        guard authority == expectedAuthority else { return nil }
        noticeGeneration &+= 1
        state = .pending
        return Attempt(authority: expectedAuthority, generation: noticeGeneration)
    }

    func resolve(_ outcome: PlaybackReceiptDrainOutcome, retry: Bool, for attempt: Attempt) {
        guard owns(attempt) else { return }
        state = .resolved(outcome, retry: retry)
    }

    /// Backgrounding, a hard gate, or an incompatible library retires the current notice without changing the
    /// active authority. A later foreground attempt can therefore begin under the same runtime generation.
    func retire() {
        noticeGeneration &+= 1
        state = .idle
    }

    func dismissRecovered(authority expectedAuthority: String) {
        guard authority == expectedAuthority, state == .recovered else { return }
        noticeGeneration &+= 1
        state = .idle
    }

    /// The view hides old state in the same render that observes a changed task identity, even if SwiftUI has not
    /// run the corresponding change callback yet.
    func visibleState(authority expectedAuthority: String) -> PlaybackReceiptRecoveryState {
        authority == expectedAuthority ? state : .idle
    }

    private func owns(_ attempt: Attempt) -> Bool {
        authority == attempt.authority && noticeGeneration == attempt.generation
    }
}
