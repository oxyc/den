import DenKit
import Foundation

/// Real addon-backed Sources (T2): resolves the title's IMDb id (TMDB bridge) and fans out to the
/// user's configured addons via `AddonResolver`, returning their streams in the order the addons gave.
/// Den doesn't rank or filter on-device — that's the addon's job. Empty when no addons are configured
/// (the shipped default → a clean "no streams" UI).
struct AddonSourcesProvider: ProfileScopedSourcesProviding {
    let store: AddonStore
    let clients: AddonClientFactory
    let idSource: any ExternalIDSource
    let registry: AddonRegistry
    var deadStreams: DeadStreamStore?
    /// The title's own language, for sinking dubs. Supplied by the app (TMDB knows it; the addon does
    /// not). Absent — a provider built before metadata is available — leaves the order untouched.
    var originalLanguageFor: (@Sendable (MediaIdentifier) async -> String?)?
    /// Read for each resolution rather than captured at app launch: the active profile and its preference can both
    /// change while this process-wide provider stays alive.
    var preferredAudioLanguage: @Sendable () async -> String?
    /// Read per resolution so profile switches and interface-language edits cannot reuse localized copy.
    var interfaceLocale: @Sendable () async -> String
    let cacheWarmOwner: AddonStreamCacheWarmOwner

    /// Manifest URLs of addons that actually provide streams — a catalog/subtitle-only addon is skipped
    /// (Stremio routes by declared `resources`), so we don't fire a doomed `/stream` request at it.
    private func streamInstallations() async -> [AddonRegistry.StreamInstallation] {
        await registry.streamInstallations(await store.manifestURLs)
    }

    func sources(for id: MediaIdentifier) async -> [RankedStream] {
        if case .streams(let s, _) = await resolveSources(for: id) { return s }
        return []
    }

    /// Episode streams (M3-05) — resolved via `tt:S:E` through the AddonResolver.
    func sources(for id: MediaIdentifier, season: Int, episode: Int) async -> [RankedStream] {
        if case .streams(let s, _) = await resolveSources(for: id, season: season, episode: episode) { return s }
        return []
    }

    /// The Sources screen's reason-carrying entry point (movie titles). The play paths above only need
    /// the array; this preserves *why* it's empty so the screen can say "not on IMDb" vs "no plugins".
    func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
        await resolve(id, season: nil, episode: nil, preferredAudioLanguage: await preferredAudioLanguage(),
                      interfaceLocale: await interfaceLocale())
    }

    func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
        await resolve(id, season: season, episode: episode,
                      preferredAudioLanguage: await preferredAudioLanguage(), interfaceLocale: await interfaceLocale())
    }

    func resolveSources(for id: MediaIdentifier, scope: StreamResolutionScope) async -> SourcesResolution {
        await resolve(id, season: nil, episode: nil, preferredAudioLanguage: scope.preferredAudioLanguage,
                      interfaceLocale: scope.interfaceLocale,
                      earlyAnswer: scope.earlyAnswer)
    }

    func resolveSources(for id: MediaIdentifier, season: Int, episode: Int,
                        scope: StreamResolutionScope) async -> SourcesResolution {
        await resolve(id, season: season, episode: episode,
                      preferredAudioLanguage: scope.preferredAudioLanguage, interfaceLocale: scope.interfaceLocale,
                      earlyAnswer: scope.earlyAnswer)
    }

    func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution {
        await resolve(id, season: season, episode: episode,
                      preferredAudioLanguage: await preferredAudioLanguage(),
                      interfaceLocale: await interfaceLocale(), fresh: true)
    }

    func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?,
                        scope: StreamResolutionScope) async -> SourcesResolution {
        await resolve(id, season: season, episode: episode,
                      preferredAudioLanguage: scope.preferredAudioLanguage, interfaceLocale: scope.interfaceLocale,
                      fresh: true,
                      cacheWarmScope: scope.cacheWarmScope)
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private func resolve(_ id: MediaIdentifier, season: Int?, episode: Int?,
                         preferredAudioLanguage: String?, interfaceLocale: String, fresh: Bool = false,
                         earlyAnswer: Bool = false, cacheWarmScope: String? = nil,
                         allowCinemaRecordings: Bool = false) async -> SourcesResolution {
        let ep = season.map { "S\($0)E\(episode ?? 0)" } ?? ""
        let tag = "\(id.mediaType.rawValue) tmdb:\(id.id.rawValue)\(ep)"
        let installations = await streamInstallations()
        guard !installations.isEmpty else {
            let total = await store.manifestURLs.count
            DenLog.shared.warning(.addon, "sources \(tag) → NO stream addons (0 of \(total) addon(s) provide `stream`)")
            return .noStreamAddons
        }
        let addons = installations.map { clients.streams($0, interfaceLocale: interfaceLocale) }
        let resolver = AddonResolver(addons: addons, idResolver: IDResolver(source: idSource))
        let streams: [RankedStream]
        let caveat: StreamListCaveat
        let result = await resolver.resolveResult(id, season: season, episode: episode, fresh: fresh,
                                                  earlyAnswer: earlyAnswer,
                                                  allowCinemaRecordings: allowCinemaRecordings)
        if let cacheWarmScope { cacheWarmOwner.start(result.cacheWarm, scope: cacheWarmScope) }
        if result.sourcePresentationUpdateRequired {
            DenLog.shared.notice(.addon, "sources \(tag) → source presentation requires a client update")
            return .updateRequired
        }
        switch result.outcome {
        case .streams(let ranked, let listCaveat):
            caveat = listCaveat
            // Preserve server/addon order. Hearth owns source ranking; Den applies only device-local
            // memories below.
            streams = ranked
        case .confirmedEmpty:
            DenLog.shared.info(.addon,
                "sources \(tag) → 0 stream(s), \(installations.count) addon(s) confirmed empty")
            return .noSources
        case .onlyCinemaRecordings:
            return .onlyCinemaRecordings
        case .noIMDb:
            DenLog.shared.warning(.addon, "sources \(tag) → no IMDb id (TMDB external_ids null) — can't query tt-keyed addons")
            return .notOnIMDb
        case .undetermined:
            DenLog.shared.warning(.addon, "sources \(tag) → undetermined (addon(s) unreachable / id lookup faulted)")
            return .unreachable
        case .sourcesUnanswered(let missed):
            DenLog.shared.warning(.addon, "sources \(tag) → 0 stream(s), \(missed) source(s) behind the addons "
                                  + "didn't answer — no verdict")
            return .sourcesUnanswered
        case .degraded(let scope):
            DenLog.shared.warning(.addon, "sources \(tag) → degraded (scope=\(scope.rawValue))")
            return .degraded(scope: scope)
        case .refreshLimited:
            DenLog.shared.notice(.addon, "sources \(tag) → fresh rebuild limited; retaining the prior list")
            return .refreshLimited
        }
        // What this device learnt by playing — software decodes and never-played files sink, dead links drop —
        // applied by the rule the iPhone uses too, so a stale link doesn't keep resurfacing.
        let dead = await deadStreams?.liveIdentities() ?? []
        let content = DeadStreamStore.contentKey(id, season: season, episode: episode)
        let filtered = DeadStreamStore.applyingMemories(streams, content: content, dead: dead)
        DenLog.shared.info(.addon,
            "sources \(tag) → \(streams.count) stream(s) from \(installations.count) addon(s), "
                + "\(streams.count - filtered.count) dropped dead")
        // Everything filtered out as dead reads as "no sources" (all known-bad), not a hard failure.
        return filtered.isEmpty ? .noSources : .streams(filtered, caveat: caveat)
    }

    func resolveCinemaRecordings(for id: MediaIdentifier, season: Int?, episode: Int?) async
        -> SourcesResolution {
        await resolve(id, season: season, episode: episode,
                      preferredAudioLanguage: await preferredAudioLanguage(),
                      interfaceLocale: await interfaceLocale(),
                      allowCinemaRecordings: true)
    }

    func resolveCinemaRecordings(for id: MediaIdentifier, season: Int?, episode: Int?,
                                 scope: StreamResolutionScope) async -> SourcesResolution {
        await resolve(id, season: season, episode: episode,
                      preferredAudioLanguage: scope.preferredAudioLanguage,
                      interfaceLocale: scope.interfaceLocale,
                      allowCinemaRecordings: true)
    }

    func availability(for id: MediaIdentifier) async -> StreamAvailabilityState {
        await availability(id, season: nil, episode: nil)
    }

    func availability(for id: MediaIdentifier, season: Int, episode: Int) async -> StreamAvailabilityState {
        await availability(id, season: season, episode: episode)
    }

    private func availability(_ id: MediaIdentifier, season: Int?, episode: Int?) async -> StreamAvailabilityState {
        let installations = await streamInstallations()
        guard !installations.isEmpty else { return .unknown }   // no stream addons → can't determine
        let addons = installations.map { clients.availability($0.manifestURL) }
        let resolver = AddonResolver(addons: addons, idResolver: IDResolver(source: idSource))
        return StreamAvailabilityState(await resolver.resolveOutcome(id, season: season, episode: episode))
    }
}
