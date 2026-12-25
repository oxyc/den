import DenKit
import SwiftUI

/// One visibility policy for the related shelf's initial items and every page appended to it. Keeping this
/// separate from `PosterRow` makes the IDs the view presents directly testable without rendering SwiftUI.
struct RelatedRowVisibility {
    let filter: (_ items: [MediaItem], _ ignoringYearFloor: Bool) -> [MediaItem]

    func items(for row: MediaRow) -> [MediaItem] {
        filter(row.items, row.id.hasPrefix("collection-") || row.id.hasPrefix("franchise-"))
    }

    func moreLikeThis(_ items: [MediaItem]) -> [MediaItem] {
        filter(items, false)
    }
}

/// DetailView's below-the-fold sections and their supporting builders: genre/related tightening, the
/// cast row, and the Sources / Trailer action buttons. Split out of DetailView.swift to keep that file
/// (and the `DetailView` type body) within length limits; behavior is unchanged.
extension DetailView {
    /// This title's library status. Read through its view-owned cell, so the page redraws for a write to this title
    /// and not for one to any other.
    func titleStatus(_ detail: MediaDetail) -> WatchStatus? {
        titleObserver.record(for: detail.identifier, in: app.library)?.status.value
    }

    var relatedVisibility: RelatedRowVisibility {
        let excluded = app.excludedFromRecommendations()
        return RelatedRowVisibility { items, ignoringYearFloor in
            TitleRelatedRows.visible(app.discoveryVisible(items, ignoringYearFloor: ignoringYearFloor),
                                     excluded: excluded)
        }
    }

    /// Genre line led by the corpus's authoritative primary genre (DT-E AC7) when it knows the title —
    /// so a Crime+Drama+Sci-Fi title reads as what it *is* first; remaining TMDB genres follow. Unknown
    /// title → the TMDB genres unchanged.
    static func genreLine(_ detail: MediaDetail, labels: [MediaIdentifier: IndexRecord]) -> String {
        let names = detail.genres.map(\.name)
        guard let lead = labels[detail.identifier]?.primaryGenre else {
            return names.joined(separator: " · ")
        }
        return ([lead] + names.filter { $0 != lead }).joined(separator: " · ")
    }

    /// A related row's first-page items, visibility-filtered.
    ///
    /// More Like This is shown in atlas's order with nothing dropped for genre. atlas ranks across genres on
    /// purpose — The Wire's best neighbours, The Corner and Show Me a Hero, are not Crime — and a same-primary-
    /// genre filter here threw away 38% of its row, leaving a title with a rare primary genre almost nothing.
    func relatedItems(_ row: MediaRow) -> [MediaItem] {
        // Full discovery gate at build time (genres/languages/anime + hide-watched) — PosterRow no longer
        // re-filters in `body`, so the parent owns visibility. A franchise/collection row is exempt from the
        // recency floor so an old series isn't shown holed (opening a 2024 sequel still lists the '79/'86
        // originals).
        relatedVisibility.items(for: row)
    }

    /// The opaque page below the hero: reactions, seasons (series), cast & crew, and the related rows. Each
    /// row is its own **full-width** focus section so moving up from a carousel scrolled far right still finds
    /// the (narrow, left-aligned) row above. It scrolls over the static hero video, which then "disappears".
    func belowFold(_ bundle: DetailBundle) -> some View {
        let detail = bundle.detail
        return VStack(alignment: .leading, spacing: 36) {
            ReactionControl(item: detail.asItem)
                .frame(maxWidth: .infinity, alignment: .leading).focusSection()
            // The title's iconic studios, each a link to its page. Down here rather than in the header: they load
            // late, and anything focusable above Play takes it from being the first control on the page.
            // In scopes of their own, as is each section below that reads what the model fills in after the page is up:
            // a late row or the studios redraw that section, not the page.
            ObservationScope {
                studioSection
            }
            // What this title has on the debrid right now. Above the seasons, since for a series it is
            // usually the season pass below that put it there. Renders nothing when nothing is queued.
            ObservationScope {
                if app.canManageDownloads {
                    TitleDownloadsNote(entries: app.downloads.entries(for: detail.identifier))
                }
            }
            if !detail.seasons.isEmpty {
                SeasonsSection(detail: detail, libraryWatched: titleStatus(detail) == .watched,
                               defaultSeason: seriesProgress(detail).latestSeason,
                               notice: $notice)
                    .frame(maxWidth: .infinity, alignment: .leading).focusSection()
            }
            // The cast + related carousels sit a full screen down, so defer their construction until scrolled
            // near (LazyVStack) — opening a detail page shouldn't eagerly build 2–6 off-screen PosterRows.
            // Reactions/Seasons stay in the OUTER VStack: they're visible on arrival, and keeping them out of
            // the lazy cull means scrolling past them doesn't tear down + reset their state (the season tab).
            LazyVStack(alignment: .leading, spacing: 36) {
                if !bundle.credits.cast.isEmpty {
                    castRow(bundle.credits)
                        .frame(maxWidth: .infinity, alignment: .leading).focusSection()
                }
                ObservationScope {
                    versionsRecoverySection
                    ForEach(model?.relatedRows ?? []) { row in
                        // Hide incomplete/unavailable from related rows too (the person page is
                        // the one place that shows everything).
                        let items = relatedItems(row)
                        if !items.isEmpty {
                            PosterRow(title: row.title, heading: row.heading, items: items, images: app.images,
                                      loadMore: relatedPager(for: row), caption: relatedCaption(for: row)).focusSection()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 60)
        .padding(.vertical, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black)
    }

    private struct CastEntry: Hashable {
        let id: TMDBID
        let name: String
        let subtitle: String
        let profilePath: String?
    }

    private func castEntries(_ credits: Credits) -> [CastEntry] {
        var entries: [CastEntry] = []
        if let director = credits.director {
            entries.append(CastEntry(id: director.id, name: director.name,
                                     subtitle: "Director", profilePath: director.profilePath))
        }
        entries += credits.topCast().map {
            CastEntry(id: $0.id, name: $0.name, subtitle: $0.character, profilePath: $0.profilePath)
        }
        return entries
    }

    private func castRow(_ credits: Credits) -> some View {
        let entries = castEntries(credits)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Cast & Crew").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            // UICollectionView-backed so focus returns to the card you left (V2-31).
            FocusMemoryRow(items: entries, itemWidth: 180, itemHeight: 280,
                           prefetchURL: { app.images.profile($0.profilePath) },
                           accessibilityID: { "person_\($0.id.rawValue)" },
                           accessibilityLabel: { $0.subtitle.isEmpty ? $0.name : "\($0.name), \($0.subtitle)" },
                           onSelect: {
                               castFocusTargetID = $0.id
                               castFocusReturnDepth = navigationDepth
                               castFocusReturnTab = router.selectedTab
                               router.push(PersonRoute(id: $0.id))
                           },
                           content: { entry, focused in
                PersonCard(id: entry.id, name: entry.name, subtitle: entry.subtitle,
                           profilePath: entry.profilePath, images: app.images, staticFocus: focused)
            })
            .restoringFocus(on: castFocusTargetID.flatMap { id in entries.first { $0.id == id } },
                            when: castFocusRestorationRequest)
            .frame(height: 280 + 56)
        }
    }

    /// The content warnings to surface on this title (CW-01): the resolved (confirmed, spoiler-safe) set,
    /// narrowed to the categories the user picked. Nothing picked shows every confirmed warning, as Settings ›
    /// Content Warnings says, and as Den on the web does.
    func displayedWarnings() -> [ContentWarning] {
        let shown = app.preferences.shownWarningCategories
        let warnings = model?.contentWarnings ?? []
        return shown.isEmpty ? warnings : warnings.filter { shown.contains($0.category ?? "") }
    }

    /// A small, quiet content-warnings note pinned to the hero's upper-right (CW-01). Readable — full
    /// labels, no truncation — right-aligned, with a soft shadow so it stays legible over the backdrop.
    @ViewBuilder
    func contentWarningsOverlay() -> some View {
        let shown = displayedWarnings()
        if !shown.isEmpty {
            VStack(alignment: .trailing, spacing: 3) {
                Text("Content warnings").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                ForEach(shown) { warning in
                    Text(warning.displayName.localizedCapitalized).font(.caption).foregroundStyle(.secondary)
                }
                // doesthedogdie's API terms (§6) require this phrase, word for word, wherever their data shows.
                Text(verbatim: "Powered by DoesTheDogDie.com").font(.caption2).foregroundStyle(.tertiary)
            }
            .multilineTextAlignment(.trailing)
            .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
            .padding(.top, 40)
            .padding(.trailing, 60)
            .accessibilityIdentifier("content_warnings")
        }
    }

    /// "Seen" — a film toggles; a series asks which season.
    ///
    /// The picker carries "All seasons", which is exactly what this button used to do for a series, so nothing
    /// is lost by asking: the whole-series press is one row down instead of being the only thing on offer.
    /// A series with a single season has nothing to choose between, so it skips the picker and marks the lot.
    @ViewBuilder
    func seenButton(_ detail: MediaDetail, isSeries: Bool, isSeen: Bool) -> some View {
        Button {
            if isSeries, regularSeasons(detail).count > 1 {
                seasonAction = .markSeen
            } else if isSeries {
                markSeasons(detail, season: nil)
            } else {
                Task { await app.library.toggleWatched(detail.asItem) }
            }
        } label: {
            Label(isSeen ? "Seen" : "Mark Seen",
                  systemImage: isSeen ? "checkmark.circle.fill" : "eye")
        }
        .accessibilityIdentifier("seen_button")
    }

    /// Series only: open the season picker to download one.
    ///
    /// This was a button beside the season tabs, which on tvOS could not be aimed — selection follows focus
    /// across that strip, so reaching the button re-opened a different season on the way and it acted on that
    /// one. Here the press asks which season it means.
    @ViewBuilder
    func seasonDownloadButton(_ detail: MediaDetail, isSeries: Bool) -> some View {
        if app.canManageDownloads, isSeries, policyBlocks(detail) == false {
            Button { seasonAction = .download } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .accessibilityIdentifier("season_download_button")
        }
    }

    /// The picker behind Seen and Download. Regular seasons only: every count in the app skips season 0, so a
    /// mark there could never be reflected, and "download a season" does not mean the featurettes either.
    @ViewBuilder
    func seasonPicker(_ action: SeasonAction, detail: MediaDetail) -> some View {
        let seasons = regularSeasons(detail)
        SeasonActionView(action: action, seasons: seasons,
                         watched: watchedSeasons(detail, seasons: seasons)) { season in
            switch action {
            case .markSeen: markSeasons(detail, season: season)
            case .download: if let season { startSeasonDownload(detail, season: season) }
            }
        }
    }

    /// The seasons a viewer can pick between, in order: season 0 (specials) and empty seasons are left out.
    private func regularSeasons(_ detail: MediaDetail) -> [Season] {
        detail.seasons
            .filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
            .sorted { $0.seasonNumber < $1.seasonNumber }
    }

    /// Seasons whose every aired episode is already watched — the same rule the series' own watched label
    /// uses, so the picker's checkmarks and the count on the page cannot disagree.
    private func watchedSeasons(_ detail: MediaDetail, seasons: [Season]) -> Set<Int> {
        var done: Set<Int> = []
        for season in seasons {
            let coords = app.episodeProgress.cascadeCoords(detail, season: season.seasonNumber)
            guard !coords.isEmpty else { continue }
            if coords.allSatisfy({
                app.episodeProgress.isWatched(series: detail.identifier, season: $0.season, episode: $0.episode)
            }) { done.insert(season.seasonNumber) }
        }
        return done
    }

    /// Mark one season, or the whole series, watched — or unwatched when it already is.
    ///
    /// Only decides the toggle's direction (and the notice's wording) here; the write itself —
    /// `markEpisodes` plus keeping the library's own watched flag in step for the whole-series case
    /// (AUD-02) — is `SeriesWatchedCascade.set`, shared with every other "mark watched" entry point.
    private func markSeasons(_ detail: MediaDetail, season: Int?) {
        let coords = app.episodeProgress.cascadeCoords(detail, season: season)
        guard !coords.isEmpty else { return }
        let seen = coords.allSatisfy {
            app.episodeProgress.isWatched(series: detail.identifier, season: $0.season, episode: $0.episode)
        }
        Task {
            await SeriesWatchedCascade.set(detail, watched: !seen, season: season,
                                           library: app.library, episodes: app.episodeProgress)
        }
        let what = season.map { "Season \($0)" } ?? "The whole series"
        notice = seen ? "\(what) marked unwatched." : "\(what) marked watched."
    }

    /// Start a season's durable Hearth download request.
    private func startSeasonDownload(_ detail: MediaDetail, season: Int) {
        guard app.canManageDownloads,
              let decision = currentPolicyDecision(for: detail), decision.allows else { return }
        notice = "Starting Season \(season)’s downloads — you can leave, this carries on."
        Task {
            let state = await app.downloads.startDurableSeason(
                detail.identifier, season: season, canApply: { decision.allows }
            )
            if decision.allows, let correction = state.durableStartNotice { notice = correction }
        }
    }

    /// A movie's counterpart to Download Season. It stays present while queued so focus remains stable.
    @ViewBuilder
    func movieDownloadButton(_ detail: MediaDetail) -> some View {
        if app.canManageDownloads, detail.identifier.mediaType == .movie, policyBlocks(detail) == false {
            let queued = app.downloads.isDownloading(detail.identifier)
            Button {
                guard busy == nil, !queued else { return }
                guard let decision = currentPolicyDecision(for: detail), decision.allows else { return }
                busy = "download"
                notice = DownloadQueue.startedNotice
                Task {
                    guard decision.allows else { busy = nil; return }
                    let state = await app.downloads.startDurable(
                        detail.identifier, canApply: { decision.allows }
                    )
                    guard decision.allows else { busy = nil; return }
                    if let correction = state.durableStartNotice { notice = correction }
                    busy = nil
                }
            } label: {
                Label(queued ? "Downloading" : "Download", systemImage: "arrow.down.circle")
            }
            .busyDimmed(busy != nil || queued)
            .accessibilityIdentifier("movie_download_button")
        }
    }

    /// The Trailer button — shown only when there's a trailer worth a dedicated button (hidden when the
    /// primary button already plays the trailer, or when none is available).
    @ViewBuilder
    func trailerButton(_ bundle: DetailBundle, noStreams: Bool, isSeries: Bool) -> some View {
        let state = trailerState
        if TrailerButtonState.isShown(noStreams: noStreams, isSeries: isSeries, state: state),
           policyBlocks(bundle.detail) == false {
            let retrying = TrailerButtonState.isRetry(state)
            Button {
                guard busy == nil else { return }
                if retrying {
                    // Re-resolve from scratch: the failed player and any remembered answer (whose capability may
                    // have expired) are dropped first, so this is one fresh player/resolution, not a replay.
                    Task { await retryTrailer(bundle) }
                    return
                }
                // Already playing muted behind the hero → expand that same player fullscreen (seamless,
                // unmuted). Otherwise (YouTube-only / autoplay off) fall back to resolving + playing it.
                if let trailerPlayer {
                    trailerPlayer.expand { trailerExpanded = false }
                    trailerExpanded = true
                } else {
                    Task { busy = "trailer"; await playTrailer(bundle); busy = nil }
                }
            } label: {
                HStack(spacing: 10) {
                    if retrying {
                        Label("Retry trailer", systemImage: "arrow.clockwise")
                    } else {
                        Label("Trailer", systemImage: "movieclapper")
                    }
                    if busy == "trailer" { ProgressView().accessibilityLabel("Loading") }
                }
            }
            .busyDimmed(busy != nil)
            .accessibilityHint(trailerFailureHint(state))
            .accessibilityIdentifier("trailer_button")
        }
    }

    /// Infinite scroll for "More Like This": the title's later recommendation pages, then the index's neighbours
    /// further and further down (`DetailModel.moreLikeThisPager`), each page visibility-filtered like the first.
    /// "More from <studio>" pages on through the studio's titles, gated like its first page. The person and
    /// franchise rows hold their whole list up front, so they need no pager.
    func relatedPager(for row: MediaRow) -> ((Int) async throws -> [MediaItem])? {
        guard let model else { return nil }
        let app = self.app, id = identifier
        if row.id == DetailModel.studioRowID {
            return { _ in try await model.nextStudioPage(admit: { app.discoveryVisible($0) }) }
        }
        if row.id == DetailModel.suggestionsRowID {
            let visibility = relatedVisibility
            return { _ in
                do {
                    return try await model.nextSuggestions(admit: visibility.moreLikeThis)
                } catch is CancellationError {
                    return []
                } catch {
                    guard !Task.isCancelled else { return [] }
                    DenLog.shared.warning(.addon, "you might also like next page failed: \(error)")
                    throw error
                }
            }
        }
        guard row.id == "more-like-this" else { return nil }
        let visibility = relatedVisibility
        return model.moreLikeThisPager(
            rawPage: { try await app.discovery.recommendations(id, page: $0) },
            admit: visibility.moreLikeThis)
    }

    /// "Other versions" names each card's franchise or marks a remake under its title; other rows show the year.
    func relatedCaption(for row: MediaRow) -> ((MediaItem) -> PosterCaption?)? {
        guard row.id == DetailModel.versionsRowID, let model else { return nil }
        let (remakes, labels, locale) = (model.remakes, model.versionLabels, locale)
        return {
            DetailModel.versionCaption($0, remake: remakes.contains($0.identifier), label: labels[$0.identifier],
                                       locale: locale)
        }
    }

    func seriesState(_ detail: MediaDetail) -> SeriesWatchState {
        seriesProgress(detail).state
    }

    /// This series' episode state — read from `seriesWatch`, never from the episode store directly, so the page
    /// does not observe every mark and redraw on each save.
    func seriesProgress(_ detail: MediaDetail) -> SeriesProgressSnapshot {
        seriesWatch.snapshot(detail, in: app.episodeProgress)
    }

    /// Resolve + play a specific episode at its resume position (V2-40 Continue).
    func playEpisode(_ detail: MediaDetail, _ target: ContinueTarget,
                     decision: ProfilePolicyDecision,
                     allowCinemaRecordings: Bool = false) async {
        guard decision.allows else { return }
        let progress = app.episodeProgress
        // With the reason, so a press that couldn't ask anyone doesn't claim the episode has no source.
        guard let resolution = await decision.resolved({
            if allowCinemaRecordings {
                return await app.sources.resolveCinemaRecordings(for: detail.identifier,
                    season: target.episode.season, episode: target.episode.episode)
            }
            return await app.sources.resolveSources(for: detail.identifier, season: target.episode.season,
                                                    episode: target.episode.episode)
        }) else { return }
        if case .onlyCinemaRecordings = resolution {
            cinemaRecovery = .episode(target)
            return
        }
        guard let resolved = resolution.playable else {
            notice = resolution.playNotice(noSource: "No source found for that episode.")
            return
        }
        let headerMap = resolved.proxyHeaderMap
        // Resume at the EXACT saved position the player wrote, not `series-runtime × fraction` — TMDB's
        // runtime is a rounded whole-minute average episode length, so that landed the resume several
        // seconds off (the ~5–10s-early series resume). A .next/.start target has no saved seconds → 0.
        guard decision.allows else { return }
        let startAt = progress.resumeSeconds(series: detail.identifier,
                                             season: target.episode.season,
                                             episode: target.episode.episode)
        // Resume on the same source last watched for this episode (#1).
        let chosen = progress.chosenStream(series: detail.identifier,
                                           season: target.episode.season, episode: target.episode.episode)
        let ordered = SourcePlaybackEligibility.playableSources(in: progress.prioritizingSourceAffinity(
            resolved, series: detail.identifier, episodeStreamID: chosen
        ))
        guard !ordered.isEmpty else { notice = "No playable source is available for that episode."; return }
        let candidates = ordered.map(\.stream.url)
        guard decision.allows else { return }
        router.play(PlayRoute(candidates: candidates, startAt: startAt, title: detail.title,
                              mediaID: detail.identifier, seasonNumber: target.episode.season,
                              episodeNumber: target.episode.episode, seriesItem: detail.asItem,
                              bingeGroup: ordered.first?.stream.behaviorHints.bingeGroup,
                              headers: headerMap, streamLabels: ordered.streamLabelMap,
                              streamMetadata: ordered.streamMetadataMap,
                              streamPresentations: ordered.streamPresentationMap,
                              streamControls: ordered.streamControlMap,
                              hearthPlaybackSources: ordered.hearthPlaybackSourceMap,
                              hearthPlaybackReadiness: ordered.hearthPlaybackReadinessMap,
                              streamBingeGroups: ordered.streamBingeGroupMap,
                              firstSourceIsViewers: chosen != nil,
                              expectedRuntime: PlayRoute.runtimeSeconds(minutes: detail.runtime)))
    }
}
