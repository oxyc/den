import DenKit
import Foundation

/// Seamless-binge coordinator (VX-08): at the halfway mark it prefetches the *next* episode's ranked
/// sources, locks onto the same pack/quality via `BingePlan`, and holds a ready-to-play `PlayRoute` so the
/// player can auto-advance the instant the current episode ends — no bounce back to the list, no
/// re-resolve. Pure decisions live in `DenKit.BingePlan`; this drives the app effects (resolve, order,
/// cancel) and is created fresh per episode by `PlayerView`.
@MainActor
@Observable
final class BingeCoordinator {
    /// The prefetched next-episode route — nil until `prepareIfHalfway` resolves one (and stays nil for a
    /// season finale, an unaired next episode, or a source-less one).
    private(set) var nextRoute: PlayRoute?
    /// True only once a playable later episode is known. The credits action uses this to avoid offering a skip
    /// that merely closes a finale.
    private(set) var canAdvance = false

    private let app: AppModel
    private let seriesID: MediaIdentifier
    private let season: Int
    private let episode: Int
    private let seriesItem: MediaItem?
    private let title: String?
    private let hearthContinuityID: String?
    /// The playing episode's pack/release group, so the next episode prefers the same one (continuity).
    private var currentBingeGroup: String?
    /// The quality the series is being watched in, so consecutive episodes stay consistent (quality memory).
    private var preferredResolution: Resolution?

    private var task: Task<Void, Never>?
    private var started = false
    private var warmed = false
    /// How long before the end the next episode's CDN is warmed — late enough that the warm-up never
    /// competes with this episode's own read-ahead for long, early enough to finish well before the cut.
    private static let warmLead: TimeInterval = 180

    init(app: AppModel, seriesID: MediaIdentifier, season: Int, episode: Int, seriesItem: MediaItem?,
         title: String?, currentBingeGroup: String?, preferredResolution: Resolution?,
         hearthContinuityID: String? = nil) {
        self.app = app
        self.seriesID = seriesID
        self.season = season
        self.episode = episode
        self.seriesItem = seriesItem
        self.title = title
        self.hearthContinuityID = hearthContinuityID
        self.currentBingeGroup = currentBingeGroup
        self.preferredResolution = preferredResolution
    }

    /// Fire the prefetch once past the halfway mark (debounced to a single run). It runs even when the
    /// episode will end on "Still watching?": that is decided at the end (a press meanwhile resets it), and
    /// Continue then starts the prefetched episode at once.
    func prepareIfHalfway(time: TimeInterval, duration: TimeInterval) {
        guard !started else { return }
        guard BingePlan.shouldPrefetch(time: time, duration: duration) else { return }
        started = true
        DenLog.shared.info(.player, "next-episode prefetch: status=started")
        task = Task { await prefetchNext() }
    }

    /// Near the end, pull the first megabytes of a direct HTTPS next-episode source so auto-advance opens warm.
    /// Hearth-managed sources are never warmed directly because their delivery URL is minted by Hearth on open.
    func warmIfNearEnd(time: TimeInterval, duration: TimeInterval) {
        guard !warmed, duration > 0, duration - time <= Self.warmLead, duration - time > 30,
              let route = nextRoute, let url = route.candidates.first,
              route.hearthPlaybackSources[url] == nil else { return }
        warmed = true
        let headers = route.headers[url]
        Task.detached(priority: .utility) { await RangeWarmup.warm(url, headers: headers) }
    }

    /// Cancel an in-flight prefetch on player exit so we don't hit the addon for an episode the user has
    /// walked away from — the cancel-on-exit contract (AC4).
    func cancel() { task?.cancel(); task = nil }

    /// Follow a manual source choice. An already-started prefetch was ranked with the old affinity, so
    /// discard it and let the caller immediately resolve again with the source now on screen.
    func updateAffinity(bingeGroup: String?, preferredResolution: Resolution?) {
        guard bingeGroup != currentBingeGroup || preferredResolution != self.preferredResolution else { return }
        currentBingeGroup = bingeGroup
        self.preferredResolution = preferredResolution
        task?.cancel()
        task = nil
        nextRoute = nil
        canAdvance = false
        started = false
        warmed = false
        DenLog.shared.info(.player, "next-episode affinity updated from playing source")
    }

    /// What playing the next episode would do. Auto-advance only cares whether a route exists, but a
    /// MANUAL "Next Episode" has to be able to say why nothing happened — a finale, an episode that hasn't
    /// aired, and one with no sources are three different answers, and reporting them all as "no next
    /// episode" (or as silence) leaves the button looking broken.
    enum NextUp {
        case ready(PlayRoute)
        case finale
        case unaired(Date)
        case noSources(season: Int, episode: Int)
        /// The episode list couldn't be fetched. Reporting this as `.finale` told the viewer a series had
        /// ended because their network blinked.
        case lookupFailed
    }

    /// Resolve the next episode NOW — use the halfway prefetch if it already landed, else resolve on demand.
    /// Called by a manual "Next Episode" tap, and by a natural end that the prefetch didn't get ahead of.
    func nextUpNow() async -> NextUp {
        if let nextRoute {
            DenLog.shared.info(.player, "next episode (on demand): using the prefetched route")
            return .ready(nextRoute)
        }
        let next = await resolveNext()
        if case .ready(let route) = next {
            nextRoute = route
            canAdvance = true
        }
        DenLog.shared.info(.player, "next episode (on demand): \(Self.describe(next))")
        return next
    }

    private func prefetchNext() async {
        let outcome = await resolveNext()
        guard case .ready(let route) = outcome else {
            // `nextRoute` is the only thing a natural end reads, and this is the only thing that fills it —
            // so an outcome dropped here is an auto-advance that can never happen, and used to leave no trace.
            DenLog.shared.info(.player, "next-episode prefetch: \(Self.describe(outcome))")
            return
        }
        nextRoute = route
        canAdvance = true
        DenLog.shared.info(.player, "next-episode prefetch: status=ready sources=\(route.candidates.count)")
        if let nextSeason = route.seasonNumber, let nextEpisode = route.episodeNumber {
            await scanAhead(season: nextSeason, episode: nextEpisode)
        }
    }

    /// Have the box find the next episode's intro and credits now, while this episode still has half its runtime
    /// to go, instead of when the advance starts it (`SegmentScanClient.scanAhead`).
    private func scanAhead(season: Int, episode: Int) async {
        guard let imdb = try? await app.discovery.detail(seriesID).imdb, !Task.isCancelled else { return }
        let edge = DenEdge.baseURL()
        let status = await SegmentScanClient(httpClient: app.http, baseURL: edge).scanAhead(
            using: SkipDBClient(httpClient: app.http, baseURL: edge), imdbID: imdb, season: season,
            episode: episode, scoutInstall: await app.segmentScanInstall())
        DenLog.shared.info(.player, SkipSegmentDiagnostics.segmentScan(operation: .scanAhead, status: status))
    }

    /// A `NextUp` as one short phrase, so every outcome reads the same way in the log.
    private static func describe(_ next: NextUp) -> String {
        switch next {
        case .ready: return "status=ready"
        case .finale: return "status=finale"
        case .unaired: return "status=unaired"
        case .noSources: return "status=no_sources"
        case .lookupFailed: return "status=lookup_failed"
        }
    }

    /// The layout lists an episode TMDB's season answer doesn't hold.
    private struct EpisodeNotListed: Error {}

    /// The episode after this one, as the shared policy places it (den-core `episode_after`, the same answer the
    /// iPhone plays next): the next in the season, or at a season finale the next regular season's first. Nil only
    /// when nothing follows; a lookup that fails throws, because a network blink is not the end of a series.
    /// Whether it is out is judged by `resolveNext` from the episode's own air date, so no `lastAired` is passed.
    private func nextEpisode() async throws -> (season: Int, episode: Episode)? {
        let seasons = try await app.discovery.detail(seriesID).detail.seasons
        guard let next = SeriesProgress.episode(after: EpisodeCoord(season: season, episode: episode),
                                                in: seasons).episode else { return nil }
        let episodes = try await app.discovery.episodes(seriesID: seriesID.id, season: next.season)
        guard let found = episodes.first(where: { $0.episodeNumber == next.episode }) else {
            throw EpisodeNotListed()
        }
        if next.season != season { DenLog.shared.info(.player, "next-episode lookup: status=season_rollover") }
        return (next.season, found)
    }

    private func resolveNext() async -> NextUp {
        let found: (season: Int, episode: Episode)?
        do {
            found = try await nextEpisode()
        } catch {
            // Never silently: a lookup failure is not a finale. Keep bounded failure evidence without
            // forwarding transport/provider text into the diagnostics sinks.
            DenLog.shared.warning(.player, "next-episode lookup: status=failed")
            return .lookupFailed
        }
        guard let (nextSeason, next) = found else { return .finale }
        if Task.isCancelled { return .lookupFailed }
        // An unaired next episode (weekly-airing season, or a new season announced but not out) has nothing
        // to prefetch. One due within a few days may already be out on a streaming service, so it is asked
        // for, and only an empty answer reads as "airs on…".
        let window = next.airWindow()
        if !window.resolves, let air = window.airsOn { return .unaired(air) }
        let resolved = await app.sources.sources(for: seriesID, season: nextSeason, episode: next.episodeNumber)
        if Task.isCancelled { return .lookupFailed }
        if resolved.isEmpty {
            if let air = window.airsOn { return .unaired(air) }
            return .noSources(season: nextSeason, episode: next.episodeNumber)
        }
        // Lock onto the same pack/quality and float the pick to the front, so it's the source the player
        // opens (warmed as candidate 0) while the rest stay as auto-fallbacks.
        let playable = SourcePlaybackEligibility.playableSources(in: resolved)
        guard !playable.isEmpty else { return .noSources(season: nextSeason, episode: next.episodeNumber) }
        let pick = BingePlan.continuationSource(from: playable, bingeGroup: currentBingeGroup,
                                                preferredResolution: preferredResolution)
        // Keyed on the URL, not `id`: an addon numbers its streams from zero per response, so with two
        // stream addons installed every id is shared and filtering by it deleted unrelated fallbacks.
        let ordered = pick.map { p in [p] + playable.filter { $0.stream.url != p.stream.url } } ?? playable
        return .ready(PlayRoute(
            candidates: ordered.map(\.stream.url), title: title, mediaID: seriesID,
            seasonNumber: nextSeason, episodeNumber: next.episodeNumber, seriesItem: seriesItem,
            episodeStillPath: next.stillPath, bingeGroup: pick?.stream.behaviorHints.bingeGroup,
            isAutoAdvance: true, episodeTitle: next.name, episodeOverview: next.overview,
            airDate: next.airDate, headers: ordered.proxyHeaderMap, streamLabels: ordered.streamLabelMap,
            streamMetadata: ordered.streamMetadataMap,
            streamPresentations: ordered.streamPresentationMap,
            streamControls: ordered.streamControlMap,
            hearthPlaybackSources: ordered.hearthPlaybackSourceMap,
            hearthPlaybackReadiness: ordered.hearthPlaybackReadinessMap,
            hearthContinuityID: hearthContinuityID,
            streamBingeGroups: ordered.streamBingeGroupMap,
            expectedRuntime: PlayRoute.runtimeSeconds(minutes: next.runtime)))
    }
}
