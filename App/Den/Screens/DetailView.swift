import DenKit
import DenLibraryClient
import Observation
import SwiftUI

/// The rich detail page: backdrop/meta, ratings, overview,
/// cast → person, related/more-like-this, actions. Series seasons render too.
struct DetailView: View {
    let identifier: MediaIdentifier
    // Members are internal (not private) so the cast/related/playback helpers can live in DetailView+Sections.swift.
    @Environment(AppModel.self) var app
    @Environment(Router.self) var router
    @Environment(\.locale) var locale
    /// Reduce Motion suppresses the hero's autoplaying ambient trailer (CC-11); the still backdrop + the
    /// manual Trailer button remain.
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.displayScale) private var displayScale
    /// False while the full-screen player covers this page; the ambient trailer holds no item then.
    @Environment(\.billboardBackgroundWorkAllowed) var backgroundWorkAllowed
    @State var model: DetailModel?
    /// Resolved streams for this title (nil = still checking). Drives whether Play shows.
    @State var streams: [RankedStream]?
    /// For a series: the next-up episode's resolved streams (nil = still checking) — drives the Sources
    /// button's count, since a series has no title-level streams.
    @State var episodeStreams: [RankedStream]?
    @State var cinemaOnly = false
    enum CinemaRecovery { case movie, seriesNext, episode(ContinueTarget) }
    @State var cinemaRecovery: CinemaRecovery?
    /// The action currently resolving (shows a spinner + disables the row), and a transient
    /// notice (e.g. "no trailer").
    @State var busy: String?
    @State var notice: String?
    /// What availability resolved to (nil until it has). A genuine `.none` hides the Trailer button up-front,
    /// before any tap (UX-04); `.unreachable` (discovery didn't finish) keeps it as a Retry (#917).
    @State var trailerResolved: ResolvedTrailer?
    /// Set when the YouTube hand-off couldn't open (inline failures come from `trailerPlayer.failed`). The
    /// button then becomes a Retry rather than disabling, so tvOS focus stays on a live action.
    @State var trailerFailed = false
    /// The one classification of this page's trailer, shared with iPhone/iPad through DenKit.
    var trailerState: TrailerSurfaceState {
        .classify(resolved: trailerResolved, deliveryFailed: trailerPlayer?.failed ?? false,
                  handoffFailed: trailerFailed)
    }
    /// The shared muted player for the ambient background hero — nil until an inline (direct-URL) trailer
    /// resolves (a YouTube-only / no trailer leaves it nil, backdrop art is the fallback). The Trailer
    /// button expands this same player into `trailerExpanded` fullscreen.
    @State var trailerPlayer: TrailerPlayerModel?
    @State var trailerExpanded = false
    /// Live scroll offset, published to the behind-the-scroll `SlidingBackdrop` so the backdrop tracks the
    /// hero. Held in an @Observable so updating it re-renders only that subview, not this whole page.
    @State private var scrollModel = HeroScrollModel()
    /// The PIN typed to unlock a title over the parental ceiling.
    @State var unlockPIN = ""
    /// One asynchronous effective-policy answer drives every gated control and trailer effect on this page. Its
    /// embedded profile fence makes a result from the prior viewer unusable after a switch.
    @State var policyDecision: ProfilePolicyDecision?
    @State var policyRevision = 0
    @State private var authorityRetryRevision = 0
    /// The season picker being shown, if any — Seen or Download, asked from the actions row.
    @State var seasonAction: SeasonAction?
    @State var seriesWatch = DetailSeriesProgress()   // a series' episodes, read via `seriesProgress(_:)`
    /// A series' Ended/Returning from den-atlas's schedule (TVmaze); nil while unknown, which leaves TMDB's status.
    @State var airingStanding: SeriesAiring.Standing?
    /// The tvOS page lazily owns one exact-title cell only while mounted; visited ids are not browsing history.
    @State var titleObserver = LibraryTitleObserver()
    /// Where focus lands on arrival: the Continue hero when there is one, else Play. Declared rather than left to
    /// the focus engine, which takes the first control in reading order. Nothing focusable sits above them: the
    /// studio links are below the fold.
    enum HeroFocus: Hashable { case resume, play, watchlist, follow }
    @FocusState var heroFocus: HeroFocus?
    enum StudioFocus: Hashable { case retry, versionsRetry, maturityRetry, studio(String) }
    @FocusState var studioFocus: StudioFocus?
    @State var studioRecoveryOwnsFocus = false
    @State var castFocusTargetID: TMDBID?
    @State var castFocusReturnDepth: Int?
    @State var castFocusReturnTab: AppTab?
    @State var castFocusRestorationRequest: Int?

    var navigationDepth: Int {
        switch router.selectedTab {
        case .home: router.homePath.count
        case .movies: router.moviesPath.count
        case .series: router.seriesPath.count
        case .search: router.searchPath.count
        case .watchlist: router.watchlistPath.count
        case nil: 0
        }
    }

    var body: some View {
        let _ = app.library.presentationRevision
        Group {
            if !app.library.permitsPresentation(identifier), policyDecision?.allows != true {
                ContentUnavailableView {
                    Label("Title Unavailable", systemImage: "lock.fill")
                } description: {
                    Text("This title isn’t available for the current profile.")
                } actions: {
                    Button("Retry") {
                        Task {
                            await app.syncProfileLibraries(app.activeProfile)
                            authorityRetryRevision &+= 1
                        }
                    }
                }
                .accessibilityIdentifier("detail_profile_restricted")
            } else if let model {
                LoadableView(state: model.state,
                             emptyMessage: MetadataOnboarding.message(for: app.activeProfile.mode),
                             emptyActionLabel: MetadataOnboarding.primaryLabel(for: app.activeProfile.mode),
                             emptyAction: {
                                 MetadataOnboarding.primaryAction(for: app.activeProfile.mode, router: router)
                             },
                             secondaryActionLabel: MetadataOnboarding.secondaryLabel(for: app.activeProfile.mode),
                             secondaryAction: {
                                 MetadataOnboarding.secondaryAction(for: app.activeProfile.mode, router: router)
                             },
                             retry: { Task { await model.load(suggestionAdmit: relatedVisibility.moreLikeThis) } },
                             loadingContent: openingHero,
                             content: { bundle in
                                 content(bundle)
                             })
            } else {
                LoadingView()
            }
        }
        // Keep the screen identifier inside the toast overlay. Applying it after `toast` folds the overlay into
        // the detail element on tvOS, so VoiceOver (and UI automation) cannot reach an episode refusal at all.
        .accessibilityIdentifier("detail_\(identifier.mediaType.rawValue)_\(identifier.id.rawValue)")
        .countsRenders("DetailView")
        .toast($notice, accessibilityID: "detail_notice")
        // Surface a library write failure as the toast instead of dropping it silently (UX-06).
        .onChange(of: app.library.lastError) { _, error in
            if let error { notice = error }
        }
        .onChange(of: navigationDepth) { oldDepth, newDepth in
            guard let returnDepth = castFocusReturnDepth,
                  router.selectedTab == castFocusReturnTab,
                  oldDepth > returnDepth,
                  newDepth == returnDepth,
                  castFocusTargetID != nil else { return }
            castFocusReturnDepth = nil
            castFocusReturnTab = nil
            castFocusRestorationRequest = (castFocusRestorationRequest ?? 0) &+ 1
        }
        .onDisappear {
            model?.retireDetailRecovery()
            titleObserver.retire()
            trailerPlayer?.teardown()
        }
        .task(id: "\(detailAuthority):\(authorityRetryRevision)") {
            let decision = await app.contentPolicyDecision(identifier)
            guard decision.commit({
                policyDecision = decision
                policyRevision &+= 1
            }), decision.allows else {
                model?.retireDetailRecovery()
                model = nil
                streams = nil
                episodeStreams = nil
                trailerPlayer?.teardown()
                trailerPlayer = nil
                return
            }
            // Opening a followed title takes it off Home's follows row.
            app.followUpdates.opened(identifier, app)
            let opened = model == nil ? Perf.begin("detail: content on screen") : nil   // not on a return to the page
            model?.retireDetailRecovery()
            let created = DetailModel(id: identifier, discovery: app.discovery,
                                      ratings: app.ratings, warnings: app.contentWarnings,
                                      index: { app.indexAccess },
                                      excluded: { app.excludedFromRecommendations() },
                                      embedText: app.embedText,
                                      serverNeighbours: app.serverNeighbours)
            created.onResolvedRatings = { [weak created] ratings in
                guard created === model, decision.allows else { return }
                app.cacheRatings(ratings, for: identifier)
            }
            model = created
            // Fetch corpus labels concurrently with detail so Detail never stalls on a cold Atlas round-trip.
            async let labels: Void = app.ensureLabels(for: [identifier])
            await created.load(suggestionAdmit: relatedVisibility.moreLikeThis, opened: opened)
            await labels
            guard decision.allows, model === created else { return }
            guard app.preferences.autoplayTrailers, !reduceMotion else { return }
            _ = await app.trailers.resolve(identifier, tmdbKey: nil)
        }
        .task(id: detailAuthority) {
            // Resolve streams so Play can hide when a title has none (one query per detail). Movies only:
            // a series has no title-level streams (the Sources button is driven by `episodeStreams` below),
            // so resolving here would be a wasted addon fan-out returning empty.
            guard identifier.mediaType == .movie else { return }
            let decision = await app.contentPolicyDecision(identifier)
            guard decision.allows else { return }
            let availability = app.availability; let authority = availability.captureAuthority()
            guard let resolution = await decision.resolved({
                await app.sources.resolveSources(for: identifier)
            }) else {
                return
            }
            cinemaOnly = if case .onlyCinemaRecordings = resolution { true } else { false }
            let resolved = resolution.playable ?? []
            if streams != resolved { streams = resolved }
            // Heal the availability cache from this authoritative fetch: a title that resolves streams
            // here must not stay dimmed as "unavailable" in discovery/search (e.g. a stale verdict from
            // before a stream addon was added/swapped). Only heal positively — an empty array here can
            // be transient, so it doesn't mark unavailable.
            if !resolved.isEmpty {
                availability.confirm(identifier, available: true, authority: authority)
            }
        }
        .task(id: detailAuthority) {
            guard identifier.mediaType == .tv else { return }
            let decision = await app.contentPolicyDecision(identifier)
            guard let standing = await decision.resolved({
                await app.airing.airing(for: identifier.id)?.standing
            }) else { return }
            airingStanding = standing
        }
    }

    private var detailAuthority: String {
        _ = app.library.presentationRevision
        return "\(identifier):\(app.activeProfile.runtimeAuthorityID):"
            + app.library.presentationAuthorityRevision(for: identifier)
    }
}

private extension DetailView {
    private func content(_ bundle: DetailBundle) -> some View {
        let detail = bundle.detail
        // Backdrop + ambient trailer live BEHIND the ScrollView, never inside it — a playing trailer inside
        // the scroll makes tvOS re-seat focus and scroll the page down on landing (it only bit titles whose
        // trailer resolved slowly, e.g. a fresh uncached one). To keep the old feel where the backdrop slid
        // up WITH the hero, `SlidingBackdrop` offsets it by the live scroll position — it tracks the content
        // 1:1 but stays out of the scroll's focus path. Its re-render is isolated to that subview (reads the
        // observable's `.y`), so scrolling never re-renders the ScrollView. belowFold is opaque and covers it.
        return cinemaRecoveryAlert(ZStack {
            // A black base under the hero. The backdrop scrolls with the content and is sized to the hero,
            // so any strip the artwork doesn't cover — the bottom safe inset, a rounding seam — used to show
            // the page background (`white: 0.12`) as a grey line above the below-fold content once you
            // scrolled. `HeroScrim` already ends at full black, and the below-fold is black, so meeting
            // black here makes the seam invisible without depending on safe-area arithmetic.
            Color.black.ignoresSafeArea()
            SlidingBackdrop(scroll: scrollModel) {
                heroBackdrop(detail).ignoresSafeArea()
            }
            heroContent(bundle)
        }
            .fullScreenCover(isPresented: $trailerExpanded, onDismiss: { trailerPlayer?.collapse() }, content: {
                if let trailerPlayer {
                    TrailerFullscreenView(model: trailerPlayer) { trailerExpanded = false }
                }
            })
            .fullScreenCover(item: $seasonAction) { seasonPicker($0, detail: detail) }, bundle: bundle)
            .task(id: policyRevision) {
                // Resolve trailer availability and build the shared ambient player. Only `.inline` can
                // play inline; a YouTube-only / no trailer leaves the backdrop showing. Never blocks paint.
                resetTrailer()
                guard let decision = currentPolicyDecision(for: detail), decision.allows else { return }
                // Continue the featured billboard's trailer at its timestamp if it handed this title off
                // (same URL, no re-resolve).
                if let handoff = app.trailerHandoff.take(detail.identifier) {
                    setTrailerResolved(.inline([handoff.url]))
                    installTrailer(TrailerPlayerModel(url: handoff.url, startAt: handoff.startAt))
                    return
                }
                await resolveAmbientTrailer(bundle, decision: decision)
            }
            // A full-screen cover leaves this page mounted, so `onDisappear` never stops the trailer under the player.
            .onChange(of: backgroundWorkAllowed) { _, allowed in
                BillboardBackgroundWork.apply(allowed: allowed, to: trailerPlayer)
            }
            .task(id: seriesStreamsKey(detail)) {
                // For a series, resolve the next-up episode's streams to drive the Sources button count
                // (a series has no title-level streams). Movies use the title-level `streams` task above.
                // Keyed by the episode too: the row's entry lands after the page and moves on as episodes finish.
                guard detail.identifier.mediaType == .tv, !detail.seasons.isEmpty else { return }
                let (season, episode) = nextUp(detail)
                let availability = app.availability; let authority = availability.captureAuthority()
                let resolution = await app.sources.resolveSources(for: detail.identifier, season: season,
                                                                  episode: episode)
                cinemaOnly = if case .onlyCinemaRecordings = resolution { true } else { false }
                let resolved = resolution.playable ?? []
                if episodeStreams != resolved { episodeStreams = resolved }
                // The series' poster asks about this same episode: heal a stale dim, as a film's page does.
                if let episodeStreams, !episodeStreams.isEmpty {
                    availability.confirm(detail.identifier, episode: EpisodeCoord(season: season, episode: episode),
                                         available: true, authority: authority)
                }
            }
            .onDisappear { trailerPlayer?.teardown() }
            .releasesKeyboardOnDisappear()   // the parental-unlock PIN field (`parentalUnlock`)
    }
    /// Drop the page's trailer before the next one resolves. Each write redraws the whole page, so a value already
    /// in place is left alone.
    private func resetTrailer() {
        if let trailerPlayer {
            trailerPlayer.teardown()
            self.trailerPlayer = nil
        }
        if trailerFailed { trailerFailed = false }
    }
}

private extension DetailView {
    /// The backdrop + muted trailer + fade, sized to the hero and bled to every screen edge. Lives inside
    /// the hero section so it **scrolls with** the buttons (no fixed-background parallax).
    ///
    /// The bottom edge is bled too. It used to be excluded ("stops cleanly at the seam"), which was only
    /// safe while an aspect-fill image over-reported its height and covered the gap anyway; with the
    /// backdrop sized honestly, excluding the bottom left the hero 60pt (the bottom safe inset) shorter
    /// than the content above the fold, and that strip of page background showed as a grey line above the
    /// seam as soon as you scrolled. `HeroScrim` is full black by its last stop, so bleeding to the edge
    /// meets the black below-fold content exactly.
    @ViewBuilder
    private func heroBackdrop(_ detail: MediaDetail) -> some View {
        ZStack {
            // No backdrop → the poster stands in, blurred; see `isPortraitFallback`.
            let backdrop = app.images.backdrop(detail.backdropPath,
                                               DenImagePipeline.heroBackdropSize(displayScale: displayScale))
            DetailBackdrop(url: backdrop ?? app.images.poster(detail.posterPath, .w500),
                           isPortraitFallback: backdrop == nil, hero: true,
                           placeholder: backdrop != nil ? app.images.backdrop(detail.backdropPath, .w1280) : nil)
            // Always mounted (even before the trailer resolves) so a late player is swapped in place rather
            // than inserted as a new UIView — that late insertion into the ScrollView re-seated focus and
            // scrolled the page down on landing (only titles whose trailer resolved slowly, e.g. a fresh
            // uncached one, hit it). Transparent until it has a frame; the still backdrop shows through.
            // zoom: 1 — match DetailBackdrop's plain aspect-fill so the trailer frames the same as the still
            // it fades over (the default 1.2 letterbox-crop zoom read as the trailer punching in on cross-fade).
            AmbientTrailer(model: trailerPlayer, expanded: trailerExpanded, zoom: 1)
            HeroScrim()
        }
        .ignoresSafeArea()
    }

    private func heroContent(_ bundle: DetailBundle) -> some View {
        let detail = bundle.detail
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // HERO — one screen tall; poster/title/actions pinned near the bottom, lifted just off the
                // edge (padding.bottom) so tvOS lands initial focus here WITHOUT the on-appear scroll that
                // was hiding the top nav and dropping focus. The backdrop/trailer render BEHIND this ScrollView
                // (see content()'s SlidingBackdrop) and track the scroll, so they can't sit inside the scroll
                // and disturb focus while still sliding up with the hero.
                VStack(alignment: .leading, spacing: 24) {
                    ObservationScope { header(detail) }   // ratings, studios, maturity land late: each redraws this alone
                    continueHero(bundle).frame(maxWidth: .infinity, alignment: .leading).focusSection()
                        // Sync the library watched flag with episode completion (AUD-02), so Hide-Watched
                        // + the Watched section agree once you finish every episode.
                        .task(id: detail.identifier) {
                            guard detail.identifier.mediaType == .tv, !detail.seasons.isEmpty else { return }
                            app.episodeProgress.noteShape(detail)
                            // The hero, Play and Sources read the series' row entry, so keep the row projected.
                            app.watchedProjection.start()
                            await app.library.syncSeriesWatched(detail.asItem, isComplete: seriesState(detail).isComplete,
                                completedAt: app.episodeProgress.newestMarkAt(series: detail.identifier))
                        }
                    // Above the actions, not below: it appears only once the streams resolve, and a late
                    // insert under the buttons shoved the whole row up after focus had landed on Play.
                    if policyBlocks(detail) == true { parentalBlockedNote() } else if policyBlocks(detail) == false {
                        readinessNote(detail)
                    }
                    actions(for: bundle).frame(maxWidth: .infinity, alignment: .leading).focusSection()
                }
                .defaultFocus($heroFocus, resumable(detail) ? .resume : .play)
                .frame(maxWidth: .infinity, alignment: .bottomLeading)
                .padding(.horizontal, 60)
                .padding(.bottom, 60)   // TV-safe overscan floor; the buttons sit just above the bottom edge
                .containerRelativeFrame(.vertical, alignment: .bottom)
                .overlay(alignment: .topTrailing) { ObservationScope { contentWarningsOverlay() } }

                belowFold(bundle)
            }
        }
        // Let the hero reach the very top/edges (no gray overscan band) and give the hero its FULL screen
        // height, so the bottom-pinned buttons sit as low as they can. Content keeps explicit padding for
        // the TV-safe margins.
        .ignoresSafeArea()
        // Report the live scroll position to the behind-the-scroll backdrop so it slides up with the hero.
        // Writing to the observable in the action closure doesn't re-render this ScrollView (only the
        // SlidingBackdrop reads `.y`), so scrolling stays smooth and out of the focus path.
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y },
                                action: { _, y in scrollModel.y = y })
    }

    private func header(_ detail: MediaDetail) -> some View {
        DetailHeader(detail: detail, posterURL: app.images.poster(detail.posterPath, .w342),
                     imdbRating: model?.imdbRating, imdbVotes: model?.imdbVotes,
                     rottenTomatoes: model?.rottenTomatoes, metacritic: model?.metacritic,
                     awards: model?.awards,
                     enabledRatings: app.preferences.enabledRatingSources,
                     streams: streams,
                     preferredAudioLanguage: app.preferences.preferredAudioLanguage,
                     genreLine: Self.genreLine(detail, labels: app.indexLabels),
                     images: app.images,
                     studios: model?.studios ?? [],
                     maturityRatings: model?.maturityRatings ?? [],
                     airingStanding: airingStanding)
    }

    /// A quiet warning that Play will start with a download, shown only when NO source is ready. This page
    /// already resolves the full ranked list, so the fact is free and live here — which is why the browse
    /// surfaces don't try to carry it (their availability verdict is cached for 30 days, and readiness
    /// turns over in hours). Silent when anything is cached: Play takes the top-ranked source, and those
    /// always rank first, so it starts instantly.
    private func actions(for bundle: DetailBundle) -> some View {
        let detail = bundle.detail
        let inWatchlist = titleStatus(detail) == .watchlist
        // "Seen" reads the single library flag (AUD-02): a series completed episode by episode is synced to it in
        // content()'s task, so the watched status alone is the truth and the label always matches the toggle.
        let isSeen = titleStatus(detail) == .watched
        // No streams → the primary button becomes "Play Trailer" (and the redundant
        // separate Trailer button drops away). Shows "Play" while still checking.
        let noStreams = streams?.isEmpty == true && !cinemaOnly
        // A series' primary button plays the next-up episode (S1E1 fresh, or first-unwatched), not a trailer.
        let isSeries = detail.identifier.mediaType == .tv && !detail.seasons.isEmpty
        return HStack(spacing: 24) {
            // Over the parental ceiling Unlock stands in for Play, Sources is disabled, and the trailer and
            // download buttons stay hidden (their own conditions check it).
            playOrUnlock(bundle, noStreams: noStreams, isSeries: isSeries)

            Button {
                // Keep tvOS anchored to this exact control while its label/icon changes. Without an explicit
                // focus identity the rebuilt action row can trap directional focus here until the page reopens.
                heroFocus = .watchlist
                Task { await app.library.toggleWatchlist(detail.asItem) }
            } label: {
                Label(inWatchlist ? "In Watchlist" : "Watchlist",
                      systemImage: inWatchlist ? "checkmark" : "plus")
            }
            .focused($heroFocus, equals: .watchlist)
            .accessibilityIdentifier("watchlist_button")

            // Sources: title-level streams for a movie; the next-up episode's streams for a series (a
            // series has no title-level streams — the button shows the same episode Play targets). The
            // resolved count trails the label as a quiet dimmed digit (no plate: inside a tvOS button the
            // label is monochrome-vibrancy rendered, so it inherits the focus colour and stays legible).
            // Kept inline rather than a `some View` helper: as a cross-file extension method it tripped a
            // debug-build value-witness miscompile that crashed the actions row while building it.
            Button {
                if isSeries {
                    let up = nextUp(detail)
                    router.push(SourcesRoute(identifier: identifier, season: up.season, episode: up.episode))
                } else {
                    router.push(SourcesRoute(identifier: identifier))
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label("Sources", systemImage: "square.stack.3d.up")
                    // A series' sources are ONE episode's (the next-up one Play targets), so the trailing
                    // digit said "24" about a sixty-episode show. The coordinate answers the question that
                    // now matters — sources for *what* — and the count is one press away anyway.
                    if isSeries {
                        let up = nextUp(detail)
                        Text("S\(up.season)E\(up.episode)").font(.caption.monospacedDigit()).opacity(0.55)
                            .accessibilityLabel("for season \(up.season) episode \(up.episode)")
                    } else if let count = streams?.count, count > 0 {
                        Text("\(count)").font(.caption.monospacedDigit()).opacity(0.55)
                            .accessibilityLabel("\(count) sources")
                    }
                }
            }
            .accessibilityIdentifier("sources_button").disabled(policyBlocks(detail) != false)

            // Both season entry points live in DetailView+Sections, beside each other.
            seenButton(detail, isSeries: isSeries, isSeen: isSeen)
            seasonDownloadButton(detail, isSeries: isSeries)
            followButton(detail)

            // Buttons that come and go as sources resolve sit LAST: between Sources and Seen they slid the
            // buttons after them sideways under the focus.
            trailerButton(bundle, noStreams: noStreams, isSeries: isSeries)

            // Download Season has moved next to the season tabs (`SeasonsSection`), where the open tab says
            // which season it means. Here it could only guess, and guessed Continue Watching's.
            movieDownloadButton(detail)
        }
        .buttonStyle(.bordered)
    }

    /// follows-v1: apart from the Watchlist; what it brings appears on Home's follows row.
    private func followButton(_ detail: MediaDetail) -> some View {
        let followKey = Follows.key(detail.identifier.mediaType == .tv ? .tv : .movie, detail.identifier.id.rawValue)
        let following = app.preferences.isFollowing(followKey)
        return Button {
            heroFocus = .follow
            app.preferences.setFollow(followKey, !following)
        } label: {
            Label(following ? "Following" : "Follow", systemImage: following ? "bell.fill" : "bell")
        }
        .focused($heroFocus, equals: .follow)
        .accessibilityIdentifier("follow_button")
    }
}
