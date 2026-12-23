import DenKit
import Foundation

/// Root's command effects, shared with the decoded-inbox regressions. All retained callbacks belong to the
/// captured runtime, including the unlock retry. The policy callback is pure: Inbox commits its UI only after
/// its outer fence and playback admission have both been rechecked.
@MainActor
struct CompanionPlaybackAdmission {
    let fence: ProfileRuntimeFence
    let router: Router
    let allowed: @MainActor () -> Bool
    let parentalBlocks: @MainActor (MediaIdentifier) async -> Bool
    let resolve: @MainActor (PlayPush) async -> PlayRoute?
    let didPlay: @MainActor () -> Void
    /// Where a play reports what became of it (den-spec play-results-v1): the player made for the play reports
    /// `playing` through its request's reporter.
    let results: PlayResults?
    private let generation: UInt64

    init(fence: ProfileRuntimeFence, router: Router, allowed: @escaping @MainActor () -> Bool,
         parentalBlocks: @escaping @MainActor (MediaIdentifier) async -> Bool,
         resolve: @escaping @MainActor (PlayPush) async -> PlayRoute?,
         didPlay: @escaping @MainActor () -> Void = {},
         results: PlayResults? = nil) {
        self.fence = fence
        self.router = router
        self.allowed = allowed
        self.parentalBlocks = parentalBlocks
        self.resolve = resolve
        self.didPlay = didPlay
        self.results = results
        generation = router.contentGeneration
    }

    var isCurrent: Bool { fence.isCurrent && generation == router.contentGeneration && !Task.isCancelled }
    var acceptsPlayback: Bool { isCurrent && allowed() && router.contentAllowed }

    func blocks(_ push: PlayPush) async -> Bool { await parentalBlocks(push.identifier) }

    func blocked(_ push: PlayPush) {
        guard acceptsPlayback else { return }
        router.holdBlockedOpen(push.identifier) {
            guard acceptsPlayback else { return }
            Task { _ = await play(push) }
        }
    }

    func play(_ push: PlayPush) async -> Bool {
        guard acceptsPlayback, var route = await resolve(push), acceptsPlayback else { return false }
        route.results = results?.reporter(for: push.requestID)
        router.play(route)
        didPlay()
        return true
    }
}
