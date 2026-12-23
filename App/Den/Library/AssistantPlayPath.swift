import DenKit
import Foundation

/// Admission for one assistant effect, bound to the profile generation that accepted it. The poll checks this
/// before touching the TV queue; `AssistantPlayPath` checks it again around every asynchronous resolution and at
/// the final side effect, because cancellation alone cannot stop a source provider or trailer lookup that ignores it.
@MainActor
struct ProfileAssistantWriteAuthorization {
    private let fence: ProfileRuntimeFence

    init?(profile: ProfileSession) {
        guard profile.capabilities.acceptsAssistantWrites else { return nil }
        fence = profile.runtime.fence
    }

    var isCurrent: Bool { fence.isCurrent }

    func resolved<Value>(_ operation: () async -> Value) async -> Value? {
        guard isCurrent else { return nil }
        let value = await operation()
        return isCurrent ? value : nil
    }

    func resolvedOptional<Value>(_ operation: () async -> Value?) async -> Value? {
        guard isCurrent, let value = await operation() else { return nil }
        return isCurrent ? value : nil
    }

    @discardableResult
    func commit(_ apply: () -> Void) -> Bool {
        fence.commit(apply)
    }
}

/// An accepted assistant request to play on the TV (den-spec wire/assistant-v1.md §16), run through the path a person's
/// own Play and Trailer take: a series with no episode where Continue Watching would put it, the release and resume
/// position `remotePlayRoute` chooses (the rules of Detail's Play button), the trailer the title page plays. Playing
/// over a live player closes it and starts the new one, as a user starting another title does (`Router.play`). It
/// writes nothing to the library: playback then records progress as any playback does.
@MainActor
struct AssistantPlayPath: AssistantEffects {
    let model: AppModel
    let router: Router
    let authorization: ProfileAssistantWriteAuthorization
    /// The request being performed (set by `perform(_:at:results:)`).
    private var results: PlayResultReporter?

    init(model: AppModel, router: Router, authorization: ProfileAssistantWriteAuthorization) {
        self.model = model
        self.router = router
        self.authorization = authorization
    }

    func perform(_ action: AssistantAction, at: Date) async -> AssistantPerformed? {
        await perform(action, at: at, results: nil)
    }

    /// `results` is the request's reporter (den-spec play-results-v1): `preparing` once policy has passed, `failed`
    /// with the reason when the TV will not play it, and handed to the player the route makes, which reports `playing`
    /// from its first frame. A request that stays queued (nil) reports nothing it may take back.
    func perform(_ action: AssistantAction, at: Date, results: PlayResultReporter?) async -> AssistantPerformed? {
        // Keep the poll's admission rather than asking whichever profile happens to be active after a held queue
        // request returns. Owner → Kid → Owner is still a generation change and must not revive the first request.
        guard authorization.isCurrent, model.config.updateRequirement != .hard, router.contentAllowed else { return nil }
        let generation = model.config.playbackGeneration
        let id = MediaIdentifier(action.title.id, action.title.type)
        // This request's reporter, for the steps below.
        var request = self
        request.results = results
        switch action {
        case .play(_, let season, let episode):
            return await request.play(id, season: season, episode: episode, authorization: authorization, generation: generation)
        case .playTrailer:
            return await request.playTrailer(id, authorization: authorization, generation: generation)
        case .watchlistAdd, .watchlistRemove, .seen, .rate: return nil   // the library queue's (§6)
        }
    }

    private func play(_ id: MediaIdentifier, season: Int?, episode: Int?,
                      authorization: ProfileAssistantWriteAuthorization, generation: UInt64) async -> AssistantPerformed? {
        guard authorization.isCurrent, model.config.permitsPlayback(generation: generation), router.contentAllowed else { return nil }
        var episode = episode
        // A season alone starts at its first episode. Neither named: `remotePlayRoute` plays the series' Continue
        // Watching entry, or its first episode, as for Play on TV.
        if id.mediaType == .tv, episode == nil, season != nil { episode = 1 }
        // Nobody at the TV asked for it, so there is no PIN prompt: a title over the parental limit is refused.
        guard let decision = await authorization.resolved({ await model.contentPolicyDecision(id) }) else { return nil }
        guard model.config.permitsPlayback(generation: generation), router.contentAllowed else { return nil }
        if !decision.isCurrent || decision.blocked {
            DenLog.shared.notice(.player, "assistant: refused a play — over the parental limit")
            results?.failed(.notAllowed)
            return AssistantPerformed(refusal: "the parental limit stopped it. Unlock it on the TV to play.")
        }
        results?.preparing()
        let push = PlayPush(tmdbId: id.id.rawValue, mediaType: id.mediaType, title: "", season: season, episode: episode)
        guard var route = await authorization.resolvedOptional({
            await model.remotePlayRoute(for: push, decision: decision)
        }) else {
            // No route while this request's authority still stands is a title with nothing to play. It stays queued
            // (a later drain may find a source); a stale authority says nothing about the title.
            if authorization.isCurrent, model.config.permitsPlayback(generation: generation) { results?.failed(.noSource) }
            return nil
        }
        route.results = results
        guard model.config.permitsPlayback(generation: generation), router.contentAllowed, decision.isCurrent,
              authorization.commit({ router.play(route) }) else { return nil }
        return AssistantPerformed(title: route.title)
    }

    private func playTrailer(_ id: MediaIdentifier,
                             authorization: ProfileAssistantWriteAuthorization, generation: UInt64) async -> AssistantPerformed? {
        // A trailer is still a direct view of the title. It has no `mediaID` (and must not write feature progress),
        // so check explicitly before opening either the inline player or an external YouTube URL.
        guard let decision = await authorization.resolved({ await model.contentPolicyDecision(id) }) else { return nil }
        guard model.config.permitsPlayback(generation: generation), router.contentAllowed else { return nil }
        if !decision.isCurrent || decision.blocked {
            results?.failed(.notAllowed)
            return AssistantPerformed(refusal: "the parental limit stopped it. Unlock it on the TV to play.")
        }
        results?.preparing()
        let detail = await authorization.resolvedOptional({ try? await model.discovery.detail(id).detail })
        guard authorization.isCurrent, model.config.permitsPlayback(generation: generation), router.contentAllowed else { return nil }
        let title = detail?.title ?? ""
        guard model.config.permitsPlayback(generation: generation), router.contentAllowed, decision.isCurrent,
              let resolved = await authorization.resolved({ await model.trailers.resolve(id, tmdbKey: nil) })
        else { return nil }
        return await presentTrailer(resolved, title: title, decision: decision,
                                    authorization: authorization, generation: generation)
    }

    private func presentTrailer(_ resolved: ResolvedTrailer, title: String,
                                decision: ProfilePolicyDecision,
                                authorization: ProfileAssistantWriteAuthorization, generation: UInt64) async -> AssistantPerformed? {
        switch resolved {
        case .inline(let urls):
            var route = PlayRoute(candidates: urls, title: "\(title) — Trailer", contentPolicyID: decision.subject)
            route.results = results
            guard model.config.permitsPlayback(generation: generation), router.contentAllowed, decision.isCurrent,
                  authorization.commit({ router.play(route) }) else { return nil }
            return AssistantPerformed(title: title)
        case .youtube(let key):
            return await openTrailerOnYouTube(key, title: title, decision: decision,
                                              authorization: authorization, generation: generation)
        case .none:
            results?.failed(.noTrailer)
            return AssistantPerformed(title: title, refusal: "it has no trailer.")
        case .unreachable:
            results?.failed(.failed)
            return AssistantPerformed(title: title, refusal: "the trailer couldn't be loaded. Try again.")
        }
    }

    private func openTrailerOnYouTube(_ key: String, title: String, decision: ProfilePolicyDecision,
                                      authorization: ProfileAssistantWriteAuthorization,
                                      generation: UInt64) async -> AssistantPerformed? {
        guard let url = YouTube.watchURL(key: key) else {
            results?.failed(.failed)
            return AssistantPerformed(title: title, refusal: "the trailer couldn't be opened.")
        }
        guard authorization.isCurrent, model.config.permitsPlayback(generation: generation), router.contentAllowed else { return nil }
        let result = await ProfileExternalURL.open(url, decision: decision)
        guard authorization.isCurrent, model.config.permitsPlayback(generation: generation),
              router.contentAllowed else { return nil }
        switch result {
        // Opened outside Den's player, which has no first frame to report: the requester is left at `preparing`.
        case .opened: return AssistantPerformed(title: title)
        case .failed:
            results?.failed(.failed)
            return AssistantPerformed(title: title, refusal: "the trailer couldn't be opened.")
        case .stale: return nil
        }
    }
}
