import DenKit
import DenLibraryClient
import Foundation

/// Play on TV from a linked device, under the same rules as pressing Play in Detail: a title started from
/// the laptop resumes where it was left, on the release last watched, at the episode Continue would pick.
/// Before this it started every title at 0 on the top-ranked release, and a series at S1E1.
extension AppModel {
    /// The route for a play pushed from a linked device, or nil when no source resolves.
    func remotePlayRoute(for push: PlayPush, // swiftlint:disable:this cyclomatic_complexity function_body_length
                         decision retained: ProfilePolicyDecision? = nil) async -> PlayRoute? {
        guard config.updateRequirement != .hard, !Task.isCancelled else { return nil }
        let generation = config.playbackGeneration
        let id = push.identifier
        let decision = await retainedDecision(retained, for: id)
        guard config.permitsPlayback(generation: generation), decision.subject == id, decision.allows else { return nil }
        // Capture the admitted profile's stores now. Never re-read `activeProfile` after an await: that could
        // address the new viewer even if the retained decision is correctly rejected later.
        let library = self.library
        let progress = episodeProgress
        let projection = watchedProjection
        // Detail carries the seasons (for next-up) and the runtime (for a movie's resume). Without it the play
        // still goes ahead from what the device sent, just without those two.
        let detail: MediaDetail?
        do {
            detail = try await discovery.detail(id).detail
        } catch {
            DenLog.shared.warning(.pairing, "Play on TV: couldn't load \(id) (\(error.localizedDescription)); "
                                  + "playing without next-up or resume")
            detail = nil
        }
        guard config.permitsPlayback(generation: generation), decision.allows, !Task.isCancelled else { return nil }
        if id.mediaType == .tv {
            // `decision.resolved` below re-checks the decision after this await.
            let continuing = await Self.continuing(push, detail: detail, progress: progress, projection: projection)
            let (season, episode) = Self.remoteEpisode(season: push.season, episode: push.episode,
                                                       continuing: continuing,
                                                       seasons: detail?.seasons ?? [],
                                                       lastAired: detail?.lastEpisodeToAir)
            guard let resolved = await decision.resolved({ () async -> [RankedStream] in
                guard config.permitsPlayback(generation: generation) else { return [] }
                return await sources.sources(for: id, season: season, episode: episode)
            }), !resolved.isEmpty else { return nil }
            // A saved position only means the same thing in the same release, so prefer the one last watched.
            let chosen = progress.chosenStream(series: id, season: season, episode: episode)
            let ordered = SourcePlaybackEligibility.playableSources(in: progress.prioritizingSourceAffinity(
                resolved, series: id, episodeStreamID: chosen
            ))
            guard !ordered.isEmpty else { return nil }
            guard config.permitsPlayback(generation: generation), decision.allows, !Task.isCancelled else { return nil }
            return PlayRoute(candidates: ordered.map(\.stream.url),
                             startAt: progress.resumeSeconds(series: id, season: season, episode: episode),
                             title: "\(detail?.title ?? push.title) · S\(season)E\(episode)",
                             mediaID: id, seasonNumber: season, episodeNumber: episode, seriesItem: detail?.asItem,
                             bingeGroup: ordered.first?.stream.behaviorHints.bingeGroup,
                             headers: ordered.proxyHeaderMap, streamLabels: ordered.streamLabelMap,
                             streamMetadata: ordered.streamMetadataMap,
                             streamPresentations: ordered.streamPresentationMap,
                             streamControls: ordered.streamControlMap,
                             hearthPlaybackSources: ordered.hearthPlaybackSourceMap,
                             hearthPlaybackReadiness: ordered.hearthPlaybackReadinessMap,
                             streamBingeGroups: ordered.streamBingeGroupMap,
                             firstSourceIsViewers: chosen != nil,
                             expectedRuntime: PlayRoute.runtimeSeconds(minutes: detail?.runtime))
        }
        guard let resolved = await decision.resolved({ () async -> [RankedStream] in
            guard config.permitsPlayback(generation: generation) else { return [] }
            return await sources.sources(for: id)
        }),
              !resolved.isEmpty else { return nil }
        // So a movie started from the laptop shows its poster in Continue Watching, as one started here does.
        if let detail {
            await library.seedDisplay(detail.asItem, canCommit: {
                decision.allows && self.config.permitsPlayback(generation: generation)
            })
        }
        guard config.permitsPlayback(generation: generation), decision.allows, !Task.isCancelled else { return nil }
        let startAt = library.resumeStart(for: id, runtimeMinutes: detail?.runtime)
        guard config.permitsPlayback(generation: generation), decision.allows, !Task.isCancelled else { return nil }
        let playable = SourcePlaybackEligibility.playableSources(in: resolved)
        guard !playable.isEmpty else { return nil }
        return PlayRoute(candidates: MovieReleaseMemory.standard.resumeOrder(playable, for: id),
                         startAt: startAt,
                         title: detail?.title ?? push.title, year: detail?.year, mediaID: id,
                         headers: playable.proxyHeaderMap, streamLabels: playable.streamLabelMap,
                         streamMetadata: playable.streamMetadataMap,
                         streamPresentations: playable.streamPresentationMap,
                         streamControls: playable.streamControlMap,
                         hearthPlaybackSources: playable.hearthPlaybackSourceMap,
                         hearthPlaybackReadiness: playable.hearthPlaybackReadinessMap,
                         firstSourceIsViewers: MovieReleaseMemory.standard.chosenStream(for: id) != nil,
                         expectedRuntime: PlayRoute.runtimeSeconds(minutes: detail?.runtime))
    }

    private func retainedDecision(_ retained: ProfilePolicyDecision?,
                                  for id: MediaIdentifier) async -> ProfilePolicyDecision {
        if let retained { return retained }
        return await contentPolicyDecision(id)
    }

    /// For a push that names no episode, the one Continue Watching offers for the series right now — the row's own
    /// entry, brought up to date — or nil when the row has none for it (never started, caught up, or dismissed).
    private static func continuing(_ push: PlayPush, detail: MediaDetail?, progress: EpisodeProgressStore,
                                   projection: WatchedProjection) async -> EpisodeCoord? {
        guard push.season == nil || push.episode == nil else { return nil }
        // The layout lets the row move past a finished episode, as the title page notes it on opening.
        if let detail, !detail.seasons.isEmpty {
            progress.noteShape(detail)
        }
        _ = await projection.continueItems(mediaType: .tv)
        return projection.continueEntry(push.identifier)?.coord
    }

    /// Whether the parental limit stops a play of this title now, from its ratings in the US and the viewer's
    /// region (`ParentalControls.blocks`): a title whose ratings can't be read is blocked.
    func parentalBlocks(_ id: MediaIdentifier) async -> Bool {
        let decision = await contentPolicyDecision(id)
        return decision.isCurrent ? decision.blocked : true
    }

    /// Warm a trailer's resolution (the trailer service prewarms its download) for a title the active profile may
    /// see. Speculative, so it asks the same policy question playback does and does nothing when the answer is no:
    /// a blocked title's trailer is never requested, not merely never shown. An Owner with no limit set skips the
    /// question (and its network round trip) entirely.
    func prewarmTrailer(_ id: MediaIdentifier) async {
        if activeProfile.contentPolicy != nil {
            guard await contentPolicyDecision(id).allows else { return }
        } else if parentalControls.needsCheck(id) {
            guard !(await parentalBlocks(id)) else { return }
        }
        // A caller that gave up during the policy check (focus moved on, the billboard went away) wants no trailer.
        guard !Task.isCancelled else { return }
        _ = await trailers.resolve(id, tmdbKey: nil)
    }

    /// Resolve the effective policy once for the current profile and bind it to that session's generation. Callers
    /// with several downstream effects retain this answer instead of mixing numeric and legacy checks or re-reading
    /// whichever profile happens to be active after an await.
    func contentPolicyDecision(_ id: MediaIdentifier, // swiftlint:disable:this cyclomatic_complexity function_body_length
                               diagnostics: DenLog = .shared) async -> ProfilePolicyDecision {
        let profile = activeProfile
        let fence = profile.runtime.fence
        let blocked: Bool
        var presentationLease: LibraryModel.PresentationLease?
        var providerRevision: UInt64?
        if let policy = profile.contentPolicy {
            // A Kid's audience veto is independent of its numeric age/unrated policy. Only non-Kid sessions
            // may use the unrestricted fast path; a Kid still needs current Atlas eligibility for this title.
            if policy.permitsEverything && profile.mode != .kid {
                blocked = false
            } else if let resolver = profile.presentationResolver {
                if !resolver.isExplicitlyAuthorized(id) { providerRevision = atlasRevision }
                presentationLease = await profile.presentationLease(for: id)
                blocked = presentationLease == nil
            } else if let approved = await profile.titleApprovals?(), approved.contains(id) {
                blocked = false
            } else {
                providerRevision = atlasRevision
                let evidence = await atlas?.maturityEvidence(for: id)
                // Atlas owns the complete Kid rule: age, made-for-children admission for unrated titles, and
                // sensitive-content vetoes. Its answer is optional for compatibility with pre-0.96 servers.
                blocked = policy.blocks(id, evidence: evidence,
                                        atlasEligible: profile.mode == .kid ? evidence?.eligible : nil)
                if evidence == nil {
                    // Absent evidence is unknown maturity; the policy's own rule decides it.
                    diagnostics.notice(.player, "profile content policy: evidence_unavailable outcome="
                                       + (blocked ? "blocked" : "admitted"))
                } else if blocked {
                    let reason: String
                    if profile.mode == .kid, evidence?.eligible == false {
                        reason = "audience"
                    } else if policy.maximumAge != nil, evidence?.minimumAge != nil {
                        reason = "age_ceiling"
                    } else {
                        reason = "unknown_maturity"
                    }
                    diagnostics.notice(.player, "profile content policy: blocked reason=\(reason)")
                }
            }
        } else {
            let discovery = self.discovery
            blocked = await parentalControls.blocks(id, region: UserPreferences.effectiveWatchRegion()) {
                try await discovery.certifications(id)
            }
        }
        if !blocked, presentationLease == nil, profile.presentationResolver != nil {
            presentationLease = await profile.presentationLease(for: id)
        }
        if blocked, profile.contentPolicy == nil {
            diagnostics.notice(.player, "profile content policy: blocked reason=legacy_parental")
        }
        let missingAuthority = profile.presentationResolver != nil && presentationLease == nil
        let expectedProviderRevision = providerRevision
        return ProfilePolicyDecision(subject: id, blocked: blocked || missingAuthority,
                                     fence: fence, library: profile.library, presentationLease: presentationLease,
                                     isProviderCurrent: { [weak self] in
                                         guard let expectedProviderRevision else { return true }
                                         return self?.atlasRevision == expectedProviderRevision
                                     })
    }

    /// The episode a remote play starts: the one the device named, else the title page's pick (`seriesEpisode`).
    nonisolated static func remoteEpisode(season: Int?, episode: Int?, continuing: EpisodeCoord?, seasons: [Season],
                                          lastAired: EpisodeCoord?) -> (season: Int, episode: Int) {
        if let season, let episode { return (season, episode) }
        return seriesEpisode(continuing: continuing, seasons: seasons, lastAired: lastAired)
    }

    /// The episode a series plays when nothing names one — the title page's Play and Sources, and a remote play:
    /// the Continue Watching row's entry for it (`continuing`), else the first aired episode. A series with no entry
    /// (never started, caught up, or dismissed from the row) starts from the beginning, as it does in Den Web.
    nonisolated static func seriesEpisode(continuing: EpisodeCoord?, seasons: [Season],
                                          lastAired: EpisodeCoord?) -> (season: Int, episode: Int) {
        if let continuing { return (continuing.season, continuing.episode) }
        if let first = SeriesProgress.airedEpisodes(seasons: seasons, lastAired: lastAired).first {
            return (first.season, first.episode)
        }
        // No season has any episodes — nothing to target, so name the first season plausibly.
        return (seasons.map(\.seasonNumber).filter { $0 > 0 }.min() ?? 1, 1)
    }
}
