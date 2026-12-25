import DenKit
import SwiftUI

extension DetailView {
    /// Play the best stream (lower-ranked = fallbacks, CC-06); fall through to the trailer when there are no streams.
    func playPrimary(_ bundle: DetailBundle, trailerOnly: Bool,
                     decision: ProfilePolicyDecision,
                     allowCinemaRecordings: Bool = false) async {
        guard decision.allows else { return }
        let library = app.library
        if !trailerOnly {
            guard let resolution: SourcesResolution = await decision.resolved({
                if allowCinemaRecordings {
                    return await app.sources.resolveCinemaRecordings(for: bundle.detail.identifier,
                                                                     season: nil, episode: nil)
                }
                if let streams, !cinemaOnly { return .streams(streams) }
                return await app.sources.resolveSources(for: bundle.detail.identifier)
            }) else { return }
            if await playResolvedPrimary(resolution, bundle: bundle, library: library, decision: decision) { return }
        }
        await playTrailer(bundle, decision: decision)
    }

    private func playResolvedPrimary(_ resolution: SourcesResolution, bundle: DetailBundle,
                                     library: LibraryModel, decision: ProfilePolicyDecision) async -> Bool {
        if case .onlyCinemaRecordings = resolution {
            cinemaRecovery = .movie
            return true
        }
        let resolved = resolution.playable ?? []
        let playable = SourcePlaybackEligibility.playableSources(in: resolved)
        if !resolved.isEmpty, playable.isEmpty {
            notice = app.canManageDownloads
                ? "No source is ready to play yet. Open Sources to prepare one."
                : "No source is ready to play yet."
            return true
        }
        guard !playable.isEmpty else { return false }
        let headerMap = playable.proxyHeaderMap
        guard decision.allows else { return true }
        let startAt = library.resumeStart(for: bundle.detail.identifier, runtimeMinutes: bundle.detail.runtime)
        guard decision.allows else { return true }
        await library.seedDisplay(bundle.detail.asItem, canCommit: { decision.allows })
        guard decision.allows else { return true }
        router.play(PlayRoute(candidates: MovieReleaseMemory.standard.resumeOrder(
            playable, for: bundle.detail.identifier
        ), startAt: startAt,
                              title: bundle.detail.title, year: bundle.detail.year,
                              mediaID: bundle.detail.identifier, headers: headerMap,
                              streamLabels: playable.streamLabelMap,
                              streamMetadata: playable.streamMetadataMap,
                              streamPresentations: playable.streamPresentationMap,
                              streamControls: playable.streamControlMap,
                              hearthPlaybackSources: playable.hearthPlaybackSourceMap,
                              hearthPlaybackReadiness: playable.hearthPlaybackReadinessMap,
                              firstSourceIsViewers: MovieReleaseMemory.standard.chosenStream(
                                  for: bundle.detail.identifier) != nil,
                              expectedRuntime: PlayRoute.runtimeSeconds(minutes: bundle.detail.runtime)))
        return true
    }

    /// What Play can honestly promise for the list Play targets (the title's, or the next episode's), from the
    /// readiness the page already resolved. `.play` while it is still resolving.
    func playButtonState(_ detail: MediaDetail) -> SourceAvailability.PlayButton {
        let isSeries = detail.identifier.mediaType == .tv && !detail.seasons.isEmpty
        guard let resolved = isSeries ? episodeStreams : streams, !resolved.isEmpty, !cinemaOnly else { return .play }
        return SourceAvailability.playButton(controls: resolved.map(\.stream.sourceControl))
    }

    /// The best availability tier among the sources Play would have to prepare, for the "Needs preparing" note.
    func preparationTier(_ detail: MediaDetail) -> SourceAvailabilityTier? {
        let isSeries = detail.identifier.mediaType == .tv && !detail.seasons.isEmpty
        guard let resolved = isSeries ? episodeStreams : streams else { return nil }
        return SourceAvailability.bestPreparationTier(controls: resolved.map(\.stream.sourceControl))
    }

    @ViewBuilder
    func primaryButton(_ bundle: DetailBundle, noStreams: Bool, isSeries: Bool) -> some View {
        if !noStreams, playButtonState(bundle.detail) == .notAvailable {
            unavailablePlayButton(bundle.detail, isSeries: isSeries)
        } else {
            playButton(bundle, noStreams: noStreams, isSeries: isSeries)
        }
    }

    /// Stands in for Play when nothing can be delivered. Still a button, so focus lands where Play would and Menu
    /// pops the page as usual; it opens the Sources list, which says each source's readiness.
    private func unavailablePlayButton(_ detail: MediaDetail, isSeries: Bool) -> some View {
        Button {
            if isSeries {
                let up = nextUp(detail)
                router.push(SourcesRoute(identifier: identifier, season: up.season, episode: up.episode))
            } else {
                router.push(SourcesRoute(identifier: identifier))
            }
        } label: {
            Label("Not available to play right now", systemImage: "play.slash")
        }
        .focused($heroFocus, equals: .play)
        .accessibilityIdentifier("play_button")
    }

    private func playButton(_ bundle: DetailBundle, noStreams: Bool, isSeries: Bool) -> some View {
        let title = isSeries
            ? (TitlePrimaryAction.seriesResumes(seriesState(bundle.detail)) ? "Resume" : "Play")
            : (noStreams ? "Play Trailer" : "Play")
        return Button {
            guard busy == nil else { return }
            guard let decision = currentPolicyDecision(for: bundle.detail), decision.allows else { return }
            Task {
                busy = "play"
                if isSeries {
                    await playSeriesNext(bundle, decision: decision)
                } else {
                    await playPrimary(bundle, trailerOnly: noStreams, decision: decision)
                }
                busy = nil
            }
        } label: {
            HStack(spacing: 10) {
                Label(title, systemImage: "play.fill")
                if busy == "play" { ProgressView().accessibilityLabel("Loading") }
            }
        }
        .busyDimmed(busy != nil)
        .focused($heroFocus, equals: .play)
        .accessibilityIdentifier("play_button")
    }

    @ViewBuilder
    func continueHero(_ bundle: DetailBundle) -> some View {
        let detail = bundle.detail
        if let target = seriesContinueTarget(detail) {
            let subtitle = target.kind == .resume
                ? "Season \(target.episode.season) · Episode \(target.episode.episode)" : ""
            ContinueHero(title: target.label, subtitle: subtitle,
                         progress: Self.seriesContinueProgress(target),
                         busy: busy == "continue") {
                guard busy == nil else { return }
                guard let decision = currentPolicyDecision(for: detail), decision.allows else { return }
                Task { busy = "continue"; await playEpisode(detail, target, decision: decision); busy = nil }
            }
            .focused($heroFocus, equals: .resume)
        } else if let fraction = movieResumeFraction(detail) {
            ContinueHero(title: "Continue Watching", subtitle: detail.title,
                         progress: fraction, busy: busy == "continue") {
                guard busy == nil else { return }
                guard let decision = currentPolicyDecision(for: detail), decision.allows else { return }
                Task { busy = "continue"; await playPrimary(bundle, trailerOnly: false, decision: decision); busy = nil }
            }
            .focused($heroFocus, equals: .resume)
        }
    }

    func resumable(_ detail: MediaDetail) -> Bool {
        seriesContinueTarget(detail) != nil || movieResumeFraction(detail) != nil
    }

    private func seriesContinueTarget(_ detail: MediaDetail) -> ContinueTarget? {
        guard policyBlocks(detail) == false, detail.identifier.mediaType == .tv, !detail.seasons.isEmpty,
              let entry = app.watchedProjection.continueEntry(detail.identifier) else { return nil }
        return Self.continueTarget(entry)
    }

    static func seriesContinueProgress(_ target: ContinueTarget) -> Double {
        min(1, max(0, target.resumeFraction))
    }

    private func movieResumeFraction(_ detail: MediaDetail) -> Double? {
        guard policyBlocks(detail) == false, detail.identifier.mediaType == .movie else { return nil }
        return TitlePrimaryAction.movieResumeFraction(titleObserver.record(for: detail.identifier, in: app.library))
    }
}
