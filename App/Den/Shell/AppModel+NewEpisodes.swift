import DenKit
import Foundation

/// Deterministic production-path seams for the tvOS new-episode authority regressions. The app still builds the
/// real StreamResolver, availability cache, monitor, publication state and add-on invalidation wiring around them.
struct AppModelNewEpisodeTesting {
    let sources: any SourcesProviding
    let airing: AiringClient
    let availabilityCache: DiskCacheStore
    let topShelf: TopShelfSnapshotStore
    let monitorSuiteName: String
    let monitorDidWrite: @Sendable () -> Void
    let topShelfBeforeCommit: @Sendable () async -> Void

    init(sources: any SourcesProviding, airing: AiringClient, availabilityCache: DiskCacheStore,
         topShelf: TopShelfSnapshotStore, monitorSuiteName: String,
         monitorDidWrite: @escaping @Sendable () -> Void,
         topShelfBeforeCommit: @escaping @Sendable () async -> Void = {}) {
        self.sources = sources
        self.airing = airing
        self.availabilityCache = availabilityCache
        self.topShelf = topShelf
        self.monitorSuiteName = monitorSuiteName
        self.monitorDidWrite = monitorDidWrite
        self.topShelfBeforeCommit = topShelfBeforeCommit
    }
}

/// Home's Coming up row: its series, each captioned with its date.
struct AiringRow {
    var items: [MediaItem] = []
    var captions: [MediaIdentifier: PosterCaption] = [:]
}

/// "New episode" on the TV: the shared `NewEpisodeMonitor` over this profile's followed series, with
/// the TV's own source search and episode progress.
extension AppModel {
    /// Rebuilds from the live composition root. Recovery retains this operation, never a profile, projection or
    /// serialized artifact, so every attempt reacquires profile, provider and source revisions before final replace.
    func publishCurrentTopShelf(continuing retainedContinuing: [ContinueItem]? = nil) async {
        guard config.updateRequirement != .hard, !profileActivationPending,
              profileCoordinator?.runtimeReady != false, !libraryFormat.blocksContent else { return }
        let profile = activeProfile
        let fence = profile.runtime.fence
        let sourceAuthority = availability.captureAuthority()
        let libraryRevision = profile.library.contentRevision
        let presentationRevision = profile.library.presentationRevision
        let continuingRevision = profile.watchedProjection.topShelfRevision
        let newEpisodeItems = TopShelfSnapshotStore.newEpisodeItems(self)
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return fence.isCurrent && self.activeProfile === profile
                && self.availability.isCurrent(sourceAuthority)
                && profile.library.contentRevision == libraryRevision
                && profile.library.presentationRevision == presentationRevision
                && profile.watchedProjection.topShelfRevision == continuingRevision
                && self.config.updateRequirement != .hard && !self.libraryFormat.blocksContent
        }
        guard current() else { return }
        await newEpisodeTopShelf.publish(
            profile: profile, images: images, newEpisodes: newEpisodeItems,
            continuingRevision: continuingRevision,
            continuing: {
                if let retainedContinuing { return retainedContinuing }
                return await profile.watchedProjection.continueItems()
            },
            requiresPolicyChecks: profile.contentPolicy.map { !$0.permitsEverything }
                ?? (parentalControls.ceiling != nil),
            allows: { [weak self] id in
                guard current(), let self else { return false }
                return await self.contentPolicyDecision(id).allows
            },
            isCurrent: current,
            authority: sourceAuthority
        )
    }

    /// Every series this profile might follow (`FollowedSeries.from`): on the Watchlist, on Continue Watching,
    /// watched up to its newest episode, or marked Seen as a whole, less any taken off the row since last watched.
    /// Which are followed is den-core's to say (`NewEpisodePolicy.decide`), once their dates are known.
    var followCandidates: [FollowedSeries] {
        var continuing: [FollowedSeries.RowEntry] = []
        for case .episode(let entry) in watchedProjection.lastContinueItems(mediaType: .tv) {
            continuing.append(.init(item: entry.series, episode: entry.coord, upcoming: entry.upcoming != nil))
        }
        let caughtUp = watchedProjection.caughtUpSeries
            .compactMap { library.record($0)?.displayItem ?? watchedProjection.caughtUpItems[$0] }
            .sorted { $0.tmdbID.rawValue < $1.tmdbID.rawValue }
        return FollowedSeries.from(watchlist: library.watchlist.map(\.displayItem), continuing: continuing,
                                   caughtUp: caughtUp, seen: library.watched.map(\.displayItem),
                                   dismissed: watchedProjection.dismissedSeries)
    }

    /// Seeds the active profile's Continue Watching projection and new-episode badges synchronously from disk so
    /// caught-up weekly series and confirmed new episodes stay in place on frame 0 before Atlas answers.
    func hydrateCachedAiringAndNewEpisodes(for profile: ProfileSession) {
        guard persistsAiringScheduleCache else { return }
        let schedules = cachedAiringSchedules ?? AiringScheduleCache.load()
        cachedAiringSchedules = schedules
        if profile.watchedProjection.airing.isEmpty, !schedules.isEmpty {
            profile.watchedProjection.airing = schedules
        }
        let authority = Self.newEpisodeAuthority(
            profile: profile, libraryID: RouteResolver.libraryKeys()?.id,
            sourceAuthority: availability.captureAuthority().identity
        )
        let cached = NewEpisodeMonitor.cachedCurrent(suiteName: newEpisodeMonitorSuiteName, scope: authority)
            .filter { profile.library.permitsPresentation($0.identifier) }
        if newEpisodes.isEmpty, !cached.isEmpty, parentalControls.ceiling == nil {
            newEpisodes = cached
        }
    }

    /// One new-episode pass for the active profile: what atlas dates, a fresh source list search for each due
    /// episode (throttled per episode by the monitor), and the results published for Home and the Top Shelf. A
    /// list search only: no debrid link is asked for before Play.
    func checkNewEpisodes() async {
        let profile = activeProfile
        let fence = profile.runtime.fence
        // Capture the exact cached viewer/add-on digest before retaining either the monitor or the trigger flight.
        // Same-profile add-on replacement is a new durable throttle namespace and a replacement pass.
        let sourceAuthority = availability.captureAuthority()
        let authority = Self.newEpisodeAuthority(
            profile: profile, libraryID: RouteResolver.libraryKeys()?.id,
            sourceAuthority: sourceAuthority.identity
        )
        let monitor = newEpisodeMonitor(authority: authority, profile: profile)
        let candidates = followCandidates
        let trigger = FollowedSeries.triggerIdentity(candidates)
        _ = await newEpisodeTriggers.run(authority: "\(authority):runtime:\(profile.runtimeAuthorityID):\(trigger)") { @MainActor [weak self, profile] in
            guard let self, fence.isCurrent, self.availability.isCurrent(sourceAuthority),
                  !Task.isCancelled else { return [] }
            return await self.performNewEpisodeCheck(profile: profile, fence: fence, candidates: candidates,
                                                     monitor: monitor, sourceAuthority: sourceAuthority)
        }
    }

    /// Stable across an unchanged relaunch, but distinct for every household library, profile id and role.
    static func newEpisodeAuthority(profile: ProfileSession, libraryID: String?, sourceAuthority: String) -> String {
        "library:\(libraryID ?? "local"):profile:\(profile.identity.rawValue):\(profile.mode.rawValue)"
            + ":sources:\(sourceAuthority)"
    }

    private func newEpisodeMonitor(authority: String, profile: ProfileSession) -> NewEpisodeMonitor {
        if let monitor = newEpisodeMonitors[authority] { return monitor }
        // A replaced profile/add-on scope remains durable in its own defaults key, but retaining every historical
        // actor would grow process memory across repeated add-on edits. An in-flight pass retains its local actor.
        newEpisodeMonitors.removeAll(keepingCapacity: true)
        let legacy = profile.identity == .existingOwner ? [ProfileIdentity.existingOwner.rawValue] : []
        let monitor = NewEpisodeMonitor(suiteName: newEpisodeMonitorSuiteName, scope: authority,
                                        retiringLegacyScopes: legacy, didWrite: newEpisodeMonitorDidWrite)
        newEpisodeMonitors[authority] = monitor
        return monitor
    }

    /// A fresh source list search for a new episode, under the profile's content policy.
    private func newEpisodeSearch(sourceAuthority: TitleAvailability.AuthorityToken)
        -> @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult {
        let sources = self.sources
        return { @MainActor [weak self] series, coord in
            guard let self else { return .retry }
            let id = MediaIdentifier(series.rawValue, .tv)
            let decision = await self.contentPolicyDecision(id)
            guard decision.allows, let resolution = await decision.resolved({
                await sources.recheckSources(for: id, season: coord.season, episode: coord.episode)
            }) else { return .retry }
            // The fresh transport may ignore cancellation. Its answer belongs only to the exact source set that
            // started it; a replacement is retryable and must not consume this monitor's negative throttle.
            guard self.availability.isCurrent(sourceAuthority) else { return .retry }
            return Self.newEpisodeSearchResult(resolution)
        }
    }

    private func performNewEpisodeCheck(profile: ProfileSession, fence: ProfileRuntimeFence,
                                        candidates: [FollowedSeries],
                                        monitor: NewEpisodeMonitor,
                                        sourceAuthority: TitleAvailability.AuthorityToken) async -> [NewEpisode] {
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return fence.isCurrent && self.availability.isCurrent(sourceAuthority) && !Task.isCancelled
        }
        let progress = episodeProgress
        let search = newEpisodeSearch(sourceAuthority: sourceAuthority)
        let pass = NewEpisodePass<Void>(airing: { [airing] refs in
            await airing.airing(for: refs)
        }, dated: { @MainActor [weak self] answers in
            guard let self, current() else { return nil }
            // Continue Watching keeps a caught-up series whose next episode these dates put within its window, and
            // the row so dated is what says whether each series is caught up to its new episode.
            profile.watchedProjection.airing = answers
            let entries = await Self.continueEntries(profile.watchedProjection, store: profile.episodeProgress)
            guard current() else { return nil }
            // Read again from the row the dates just updated: a series they put back on it is caught up now.
            return .init(candidates: self.followCandidates, entries: entries, input: (), search: search,
                         isCurrent: { await current() })
        }, progress: { series, coord in
            await MainActor.run {
                let id = MediaIdentifier(series.rawValue, .tv)
                return NewEpisodePolicy.Progress(
                    fraction: progress.fraction(series: id, season: coord.season, episode: coord.episode),
                    watched: progress.isWatched(series: id, season: coord.season, episode: coord.episode))
            }
        })
        guard let outcome = await pass.run(candidates, monitor: monitor), current() else { return [] }
        // Each was found with sources, which is the verdict its series' poster asks about (`availabilityEpisode`).
        for new in outcome.current {
            availability.confirm(new.identifier, episode: new.coord, available: true,
                                 authority: sourceAuthority)
        }
        // Main-actor publication is a single non-suspending transaction after the exact source fence.
        guard availability.isCurrent(sourceAuthority) else { return [] }
        if persistsAiringScheduleCache, !outcome.airing.isEmpty {
            cachedAiringSchedules = AiringScheduleCache.save(outcome.airing)
        }
        if outcome.current != newEpisodes { newEpisodes = outcome.current }
        let followedIDs = Set(outcome.followed.map(\.id))
        let shown = outcome.airing.filter { followedIDs.contains($0.key) }
        if shown != followedAiring { followedAiring = shown }
        guard availability.isCurrent(sourceAuthority) else { return [] }
        await publishNewEpisodeTopShelf(profile: profile, fence: fence, sourceAuthority: sourceAuthority)
        return outcome.fresh
    }

    private static func newEpisodeSearchResult(_ resolution: SourcesResolution) -> NewEpisodeSearchResult {
        switch resolution {
        case .streams(let found, _): found.isEmpty ? .notFound : .found
        case .noSources, .onlyCinemaRecordings: .notFound
        case .noStreamAddons, .notOnIMDb, .unreachable, .cancelled, .sourcesUnanswered, .degraded,
             .refreshLimited, .updateRequired:
            .retry
        }
    }

    private func publishNewEpisodeTopShelf(profile: ProfileSession, fence: ProfileRuntimeFence,
                                           sourceAuthority: TitleAvailability.AuthorityToken) async {
        guard fence.isCurrent, availability.isCurrent(sourceAuthority) else { return }
        let libraryRevision = profile.library.contentRevision
        let presentationRevision = profile.library.presentationRevision
        let continuingRevision = profile.watchedProjection.topShelfRevision
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return fence.isCurrent && self.activeProfile === profile
                && self.availability.isCurrent(sourceAuthority)
                && profile.library.contentRevision == libraryRevision
                && profile.library.presentationRevision == presentationRevision
                && profile.watchedProjection.topShelfRevision == continuingRevision
        }
        guard current() else { return }
        await newEpisodeTopShelf.publish(
            profile: profile, images: images, newEpisodes: TopShelfSnapshotStore.newEpisodeItems(self),
            continuingRevision: continuingRevision,
            continuing: { profile.watchedProjection.lastContinueItems() },
            requiresPolicyChecks: profile.contentPolicy.map { !$0.permitsEverything } ?? (parentalControls.ceiling != nil),
            allows: { id in
                guard current() else { return false }
                return await self.contentPolicyDecision(id).allows
            }, isCurrent: current, authority: sourceAuthority, beforeCommit: newEpisodeTopShelfBeforeCommit)
    }

    /// Each series' episode on Continue Watching as the row has it now (`NewEpisodePass.Dated.entries`).
    /// Read once the episode store is open, so a pass at launch decides from the real row rather than one that is
    /// empty only because nothing has been read yet.
    private static func continueEntries(_ projection: WatchedProjection,
                                        store: EpisodeProgressStore) async -> [TMDBID: EpisodeCoord] {
        await store.ready()
        var entries: [TMDBID: EpisodeCoord] = [:]
        for case .episode(let entry) in await projection.continueItems(mediaType: .tv) {
            entries[entry.id.id] = entry.coord
        }
        return entries
    }

    /// Home's Coming up row from the last pass (`NewEpisodePolicy.comingUp`): each followed series' next episode or
    /// season premiere within 30 days, captioned compactly with the date first ("Fri, Nov 6" or "Fri, Nov 20 · S3").
    func comingUpRow(locale: Locale, now: Date = Date()) -> AiringRow {
        guard !followedAiring.isEmpty else { return AiringRow() }
        var known: [MediaIdentifier: MediaItem] = [:]
        for case .episode(let entry) in watchedProjection.lastContinueItems(mediaType: .tv) {
            known[entry.id] = entry.series
        }
        let caughtUp = watchedProjection.caughtUpItems
        var row = AiringRow()
        for entry in NewEpisodePolicy.comingUpRow(followedAiring, now: now, item: {
            library.record($0)?.displayItem ?? known[$0] ?? caughtUp[$0]
        }) {
            row.items.append(entry.item)
            row.captions[entry.item.identifier] = PosterCaption(
                text: entry.caption(locale: locale),
                spoken: entry.spokenCaption(locale: locale)
            )
        }
        return row
    }

    /// The new episode of a series, if it has one (observed per series, not across the whole array).
    func newEpisode(_ id: MediaIdentifier) -> NewEpisode? {
        newEpisodeCell(id)
    }

    /// The episode a series poster's availability fade asks about (`SeriesAvailability`): its new episode, else its
    /// entry on Continue Watching, else the first. nil for a film, or when nothing is asked.
    func availabilityEpisode(_ item: MediaItem) -> EpisodeCoord? {
        guard item.mediaType == .tv else { return nil }
        let entry = watchedProjection.rowEntry(item.identifier)
        return SeriesAvailability.episode(newEpisode: newEpisode(item.identifier)?.coord, continuing: entry?.coord,
                                          continuingIsOut: entry?.upcoming == nil, firstAired: item.releaseDate)
    }

    /// The series' title as the library knows it, for a new episode's slide.
    func newEpisodeItem(_ new: NewEpisode) -> MediaItem {
        library.record(new.identifier)?.displayItem
            ?? MediaItem(identifier: new.identifier, title: new.title, overview: "", posterPath: nil,
                         backdropPath: nil, voteAverage: 0, releaseDate: nil, genreIDs: [])
    }
}
