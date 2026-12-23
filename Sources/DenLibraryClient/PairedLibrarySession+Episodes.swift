import CryptoKit
import DenKit
import Foundation
import Observation
// swiftlint:disable file_length

extension PairedLibrarySession {
    /// Joins only the post-publication episode restore. Primarily a deterministic lifecycle seam; presentation
    /// never awaits it before publishing the cached title library.
    func waitForCachedEpisodePresentation() async {
        await cachedProfileEpisodeOpening?.value
    }

    /// Cache detail only when it belongs to the currently published profile authority. This cache is local and
    /// contains no new user intent, so it updates presentation without scheduling a record-log write.
    @discardableResult
    public func noteEpisodeDetail(_ detail: MediaDetail, in expectedEpisodes: EpisodeLibraryModel,
                                  from expectedLibrary: LibraryModel,
                                  whilePresenting supplied: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary), detail.mediaType == .tv else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard let scope = resolver.currentScope(),
              let episodeGeneration = expectedEpisodes.captureMutationGeneration(for: detail.identifier),
              let presentation = supplied ?? expectedLibrary.presentationLease(for: detail.identifier),
              expectedLibrary.permitsPresentation(presentation, for: detail.identifier) else { return false }
        if activeProfile?.role == .kid {
            guard resolver.isExplicitlyAuthorized(detail.identifier) else { return false }
        }
        guard current(expectedGeneration), activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              expectedLibrary.permitsPresentation(presentation),
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        return await cacheEpisodeDetail(
            detail, in: expectedEpisodes, from: expectedLibrary,
            generation: expectedGeneration, authority: expectedAuthority,
            metadataRevision: expectedMetadata, scope: scope,
            episodeGeneration: episodeGeneration, presentation: presentation
        )
    }

    /// Hydrates one synced series through the active profile's exact-title authority. A denied or unknown title
    /// never reaches either the title library or episode display cache.
    @discardableResult
    public func hydrateEpisodeMetadata(_ id: MediaIdentifier, in expectedEpisodes: EpisodeLibraryModel,
                                       from expectedLibrary: LibraryModel,
                                       notify: Bool = true) async -> Bool {
        guard id.mediaType == .tv, currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        let expectedTitleAuthority = expectedLibrary.presentationAuthorityRevision(for: id)
        guard let scope = resolver.currentScope(),
              let episodeGeneration = expectedEpisodes.captureMutationGeneration(for: id) else { return false }
        guard let detail = await resolver.resolve(id), current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata,
              resolver.currentScope() == scope,
              expectedLibrary.presentationAuthorityRevision(for: id) == expectedTitleAuthority,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        guard let presentation = expectedLibrary.admitPresentation(
            id, scope: scope, ifCurrent: expectedTitleAuthority
        ) else { return false }
        return await cacheEpisodeDetail(
            detail, in: expectedEpisodes, from: expectedLibrary,
            generation: expectedGeneration, authority: expectedAuthority,
            metadataRevision: expectedMetadata, scope: scope,
            episodeGeneration: episodeGeneration, presentation: presentation,
            notify: notify
        )
    }

    /// Hydrates a batch of synced series concurrently and emits at most one `episodeRevision` bump when the batch
    /// finishes, avoiding per-series Continue Watching reshuffles and mid-batch task cancellations.
    @discardableResult
    public func hydrateEpisodeMetadataBatch(_ ids: [MediaIdentifier], in expectedEpisodes: EpisodeLibraryModel,
                                            from expectedLibrary: LibraryModel,
                                            maxConcurrent: Int = 6) async -> Bool {
        let tvIDs = ids.filter { $0.mediaType == .tv }
        guard !tvIDs.isEmpty, currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let before = await expectedEpisodes.contentRevision
        let limit = max(1, maxConcurrent)
        var anySucceeded = false
        await withTaskGroup(of: Bool.self) { group in
            var next = 0
            while next < min(limit, tvIDs.count) {
                let id = tvIDs[next]
                next += 1
                group.addTask {
                    await self.hydrateEpisodeMetadata(
                        id, in: expectedEpisodes, from: expectedLibrary, notify: false
                    )
                }
            }
            for await succeeded in group {
                if succeeded { anySucceeded = true }
                if next < tvIDs.count, !Task.isCancelled {
                    let id = tvIDs[next]
                    next += 1
                    group.addTask {
                        await self.hydrateEpisodeMetadata(
                            id, in: expectedEpisodes, from: expectedLibrary, notify: false
                        )
                    }
                }
            }
        }
        guard current(expectedGeneration), activeProfileAuthority == expectedAuthority,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return anySucceeded }
        if await expectedEpisodes.contentRevision != before {
            episodeRevision &+= 1
        }
        return anySucceeded
    }

    /// Publishes a single `episodeRevision` bump after a caller finishes a batch of `notify: false` episode
    /// hydrations, if the episode store actually changed and the session authority is still current.
    public func publishEpisodeRevisionIfChanged(from before: Int, in expectedEpisodes: EpisodeLibraryModel,
                                                from expectedLibrary: LibraryModel) async {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return }
        if await expectedEpisodes.contentRevision != before,
           currentEpisodeContext(expectedEpisodes, expectedLibrary) {
            episodeRevision &+= 1
        }
    }

    /// Re-opens one retained title under the exact current profile policy. A Detail destination deliberately keeps
    /// its route and scroll state across same-profile control changes, but it may not reuse the old route metadata:
    /// the resolver obtains fresh maturity evidence and a fresh display, then every session fence is checked again
    /// before the title is admitted to the current presentation projection.
    public func resolvePresentationItem(
        _ id: MediaIdentifier, from expectedLibrary: LibraryModel
    ) async -> PresentationResolution {
        guard active, status == .ready, library === expectedLibrary else { return .retryable }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        let expectedTitleAuthority = expectedLibrary.presentationAuthorityRevision(for: id)
        let result = await resolver.resolveItemResult(id)
        guard current(expectedGeneration), status == .ready, library === expectedLibrary,
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata,
              expectedLibrary.presentationAuthorityRevision(for: id) == expectedTitleAuthority,
              let scope = resolver.currentScope() else { return .retryable }
        switch result {
        case .denied:
            return .denied
        case .retryable:
            return .retryable
        case .authorized(let item):
            guard item.identifier == id else { return .retryable }
            guard expectedLibrary.admitPresentation(
                id, scope: scope, ifCurrent: expectedTitleAuthority
            ) != nil else { return .retryable }
            guard current(expectedGeneration), status == .ready, library === expectedLibrary,
                  activeProfileAuthority == expectedAuthority,
                  metadataAuthorityRevision == expectedMetadata,
                  resolver.currentScope() == scope,
                  expectedLibrary.permitsPresentation(id) else { return .retryable }
            return .authorized(item)
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func cacheEpisodeDetail(
        _ detail: MediaDetail, in expectedEpisodes: EpisodeLibraryModel,
        from expectedLibrary: LibraryModel, generation expectedGeneration: UInt64,
        authority expectedAuthority: ProfileAuthority?, metadataRevision expectedMetadata: Int,
        scope: PairedTitleMetadataResolver.Scope,
        episodeGeneration: EpisodeLibraryModel.MutationGeneration,
        presentation: LibraryModel.PresentationLease,
        notify: Bool = true
    ) async -> Bool {
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard detail.mediaType == .tv, current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              expectedLibrary.permitsPresentation(presentation),
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let before = await expectedEpisodes.contentRevision
        guard current(expectedGeneration), activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              expectedLibrary.permitsPresentation(presentation),
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        do {
            guard try await expectedEpisodes.note(
                detail, authorizedGeneration: episodeGeneration
            ) else { return false }
        } catch { return false }
        guard current(expectedGeneration), activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              expectedLibrary.permitsPresentation(presentation),
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        var titleWriteSucceeded = true
        if let state = await expectedEpisodes.seriesState(for: detail.identifier), state.isComplete {
            titleWriteSucceeded = await expectedLibrary.syncSeriesWatched(
                detail.asItem, isComplete: true, whilePresenting: presentation
            )
        }
        guard current(expectedGeneration), activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              expectedLibrary.permitsPresentation(presentation),
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let metadataChanged = await expectedEpisodes.contentRevision != before
        let finalState = await expectedEpisodes.seriesState(for: detail.identifier)
        guard current(expectedGeneration), activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              expectedLibrary.permitsPresentation(presentation),
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        if metadataChanged, notify { episodeRevision &+= 1 }
        let titleMatches = finalState?.isComplete != true || expectedLibrary.isWatched(detail.identifier)
        return titleWriteSucceeded && titleMatches
    }

    /// One manual episode edit, journalled for trackers and immediately scheduled for Den convergence.
    @discardableResult
    public func setEpisodeWatched(_ watched: Bool, series: MediaItem, coord: EpisodeCoord,
                                  in expectedEpisodes: EpisodeLibraryModel,
                                  from expectedLibrary: LibraryModel,
                                  whilePresenting lease: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        guard let episodeGeneration = expectedEpisodes.captureMutationGeneration(
            for: series.identifier
        ) else { return false }
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              await resolver.authorizes(series.identifier), current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let changed: Bool
        do {
            changed = try await expectedEpisodes.record(
                series: series, season: coord.season, episode: coord.episode, progress: watched ? 1 : 0,
                authorizedGeneration: episodeGeneration, emitActivity: true
            )
        } catch { return false }
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let titleWasWatched = expectedLibrary.isWatched(series.identifier)
        var titleWriteSucceeded = true
        var desiredTitleWatched = titleWasWatched
        if let state = await expectedEpisodes.seriesState(for: series.identifier) {
            desiredTitleWatched = state.isComplete
            if state.isComplete {
                titleWriteSucceeded = await expectedLibrary.syncSeriesWatched(
                    series, isComplete: true, whilePresenting: lease
                )
            } else if expectedLibrary.isWatched(series.identifier) {
                titleWriteSucceeded = await expectedLibrary.markUnwatched(
                    series.identifier, whilePresenting: lease
                )
            }
        }
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let selection = await expectedEpisodes.selections(for: series.identifier).first { $0.coord == coord }
        let episodeMatches = watched ? selection?.progress == 1 : (selection?.progress ?? 0) <= 0
        let titleMatches = expectedLibrary.isWatched(series.identifier) == desiredTitleWatched
        if changed || titleWasWatched != expectedLibrary.isWatched(series.identifier) { publishEpisodeMutation() }
        return titleWriteSucceeded && episodeMatches && titleMatches
    }

    /// Removes an underway series or film from Continue Watching without erasing its episode progress. The episode actor
    /// owns the durable dismissal timestamp; the session supplies the same authority fence and sync publication as
    /// every other episode mutation.
    @discardableResult
    public func dismissFromContinueWatching(
        _ id: MediaIdentifier, in expectedEpisodes: EpisodeLibraryModel,
        from expectedLibrary: LibraryModel,
        whilePresenting lease: LibraryModel.PresentationLease? = nil
    ) async -> Bool {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        guard let episodeGeneration = expectedEpisodes.captureMutationGeneration(for: id) else { return false }
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard let scope = resolver.currentScope(), lease.map(expectedLibrary.permitsPresentation) ?? true,
              await resolver.authorizes(id), current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              lease.map(expectedLibrary.permitsPresentation) ?? true,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let changed: Bool
        do {
            changed = try await expectedEpisodes.dismissFromContinueWatching(
                id, authorizedGeneration: episodeGeneration
            )
        } catch { return false }
        guard changed, current(expectedGeneration), activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata, resolver.currentScope() == scope,
              lease.map(expectedLibrary.permitsPresentation) ?? true,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        publishEpisodeMutation()
        return true
    }

    /// Save an exact on-device playback position through the currently published profile runtime. Periodic player
    /// ticks use `schedulesImmediately == false` to coalesce through the normal short debounce;
    /// dismissal/completion uses true so another screen or device can observe the final position promptly. Every
    /// actor hop is fenced against profile/library replacement.
    @discardableResult
    // swiftlint:disable:next function_parameter_count
    public func recordEpisodePlayback(
        series: MediaItem, coord: EpisodeCoord, progress: Double, seconds: Double,
        playing: Bool? = nil, expectedViewing: Int? = nil,
        schedulesImmediately: Bool, in expectedEpisodes: EpisodeLibraryModel,
        from expectedLibrary: LibraryModel,
        whilePresenting lease: LibraryModel.PresentationLease? = nil
    ) async -> Bool {
        guard progress.isFinite, seconds.isFinite, seconds >= 0,
              lease.map(expectedLibrary.permitsPresentation) ?? true,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedMetadata = metadataAuthorityRevision
        guard let episodeGeneration = expectedEpisodes.captureMutationGeneration(
            for: series.identifier
        ) else { return false }
        let clamped = min(1, max(0, progress))
        let changed: Bool
        do {
            changed = try await expectedEpisodes.record(
                series: series, season: coord.season, episode: coord.episode,
                progress: clamped, seconds: seconds, playing: playing,
                expectedViewing: expectedViewing, restampsUnchanged: schedulesImmediately,
                authorizedGeneration: episodeGeneration
            )
        } catch { return false }
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        if changed {
            episodeRevision &+= 1
            schedule(immediate: schedulesImmediately)
            return true
        }
        // Periodic ticks that repeat the exact durable position are a clean no-op: no SQLite write, revision bump,
        // or sync schedule. Still reject when the store refused (e.g. reset suppression or a newer viewing).
        guard !schedulesImmediately,
              let held = await expectedEpisodes.playbackReceipt(for: series.identifier, coord: coord),
              !held.isSuppressedByReset,
              expectedViewing.map({ $0 == held.viewing }) ?? true,
              held.progress == clamped, held.seconds == seconds, held.playing == playing else { return false }
        return true
    }

    /// Bulk Seen is idempotent in both projections and uses den-core's aired-episode set.
    @discardableResult
    public func markSeriesWatched(_ detail: MediaDetail, in expectedEpisodes: EpisodeLibraryModel,
                                  from expectedLibrary: LibraryModel,
                                  whilePresenting lease: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        guard let episodeGeneration = expectedEpisodes.captureMutationGeneration(
            for: detail.identifier
        ) else { return false }
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              await resolver.authorizes(detail.identifier), current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let changed: Bool
        do {
            changed = try await expectedEpisodes.markSeriesWatched(
                detail, authorizedGeneration: episodeGeneration
            )
        } catch { return false }
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let titleWasWatched = expectedLibrary.isWatched(detail.identifier)
        let titleWriteSucceeded = await expectedLibrary.syncSeriesWatched(
            detail.asItem, isComplete: true, whilePresenting: lease
        )
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let state = await expectedEpisodes.seriesState(for: detail.identifier)
        let finalMatches = state?.isComplete == true && expectedLibrary.isWatched(detail.identifier)
        if changed || titleWasWatched != expectedLibrary.isWatched(detail.identifier) { publishEpisodeMutation() }
        return titleWriteSucceeded && finalMatches
    }

    @discardableResult
    public func markSeasonWatched(_ season: Int, detail: MediaDetail,
                                  in expectedEpisodes: EpisodeLibraryModel,
                                  from expectedLibrary: LibraryModel,
                                  whilePresenting lease: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        guard let episodeGeneration = expectedEpisodes.captureMutationGeneration(
            for: detail.identifier
        ) else { return false }
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              await resolver.authorizes(detail.identifier), current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let changed: Bool
        do {
            changed = try await expectedEpisodes.markSeasonWatched(
                detail, season: season, authorizedGeneration: episodeGeneration
            )
        } catch { return false }
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let desiredTitleWatched = await expectedEpisodes.cascadeTitleWatched(detail, watched: true)
        let titleWasWatched = expectedLibrary.isWatched(detail.identifier)
        let titleWriteSucceeded: Bool
        if desiredTitleWatched {
            titleWriteSucceeded = await expectedLibrary.syncSeriesWatched(
                detail.asItem, isComplete: true, whilePresenting: lease
            )
        } else if titleWasWatched {
            titleWriteSucceeded = await expectedLibrary.markUnwatched(
                detail.identifier, whilePresenting: lease
            )
        } else {
            titleWriteSucceeded = true
        }
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let seasonSelections = await expectedEpisodes.selections(for: detail.identifier)
            .filter { $0.coord.season == season }
        let seasonMatches = !seasonSelections.isEmpty && seasonSelections.allSatisfy { $0.progress >= 1 }
        let titleMatches = expectedLibrary.isWatched(detail.identifier) == desiredTitleWatched
        if changed || titleWasWatched != expectedLibrary.isWatched(detail.identifier) { publishEpisodeMutation() }
        return titleWriteSucceeded && seasonMatches && titleMatches
    }

    @discardableResult
    public func unwatchSeason(_ season: Int, detail: MediaDetail,
                              in expectedEpisodes: EpisodeLibraryModel,
                              from expectedLibrary: LibraryModel,
                              whilePresenting lease: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        guard let episodeGeneration = expectedEpisodes.captureMutationGeneration(
            for: detail.identifier
        ) else { return false }
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              await resolver.authorizes(detail.identifier), current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let changed: Bool
        do {
            changed = try await expectedEpisodes.unwatchSeason(
                detail.identifier, season: season, authorizedGeneration: episodeGeneration
            )
        } catch { return false }
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let titleChanged = expectedLibrary.isWatched(detail.identifier)
        let titleCleared: Bool
        if titleChanged {
            titleCleared = await expectedLibrary.markUnwatched(
                detail.identifier, whilePresenting: lease
            )
        } else {
            titleCleared = true
        }
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        if changed || titleChanged { publishEpisodeMutation() }
        let seasonCleared = await expectedEpisodes.selections(for: detail.identifier)
            .filter { $0.coord.season == season }
            .allSatisfy { $0.progress <= 0 }
        return titleCleared && seasonCleared && !expectedLibrary.isWatched(detail.identifier)
    }

    /// Call only after UI confirmation: this emits per-episode external-tracker intent plus the Den reset tombstone.
    @discardableResult
    public func unwatchSeries(_ id: MediaIdentifier, in expectedEpisodes: EpisodeLibraryModel,
                              from expectedLibrary: LibraryModel,
                              whilePresenting lease: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let expectedGeneration = generation
        let expectedAuthority = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        guard let episodeGeneration = expectedEpisodes.captureMutationGeneration(for: id) else { return false }
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              await resolver.authorizes(id), current(expectedGeneration),
              activeProfileAuthority == expectedAuthority,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let changed: Bool
        do {
            changed = try await expectedEpisodes.unwatchAll(
                id, authorizedGeneration: episodeGeneration
            )
        } catch { return false }
        guard lease.map(expectedLibrary.permitsPresentation) ?? true,
              metadataAuthorityRevision == expectedMetadata,
              currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        let titleChanged = expectedLibrary.isWatched(id)
        let titleCleared = await expectedLibrary.markUnwatched(id, whilePresenting: lease)
        guard currentEpisodeContext(expectedEpisodes, expectedLibrary) else { return false }
        if changed || titleChanged { publishEpisodeMutation() }
        let episodesCleared = await expectedEpisodes.selections(for: id).allSatisfy { $0.progress <= 0 }
        return titleCleared && episodesCleared && !expectedLibrary.isWatched(id)
    }

    private func currentEpisodeContext(_ expectedEpisodes: EpisodeLibraryModel,
                                       _ expectedLibrary: LibraryModel) -> Bool {
        active && !libraryKeyRotationInProgress && status == .ready
            && library === expectedLibrary && episodes === expectedEpisodes
            && !Task.isCancelled
    }

    private func publishEpisodeMutation() {
        episodeRevision &+= 1
        schedule(immediate: true)
    }
}
// swiftlint:enable file_length
