import DenKit
import SwiftUI
// Episode source behavior and its view intentionally share this production-path file.
// swiftlint:disable file_length

/// Navigation target for a season's episodes (M3-05).
struct SeasonRoute: Hashable {
    let seriesID: MediaIdentifier
    let season: Int
}

@MainActor
@Observable
final class SeriesEpisodesModel {
    var state: Loadable<[Episode]> = .loading
    private let seriesID: MediaIdentifier
    private let discovery: any Discovery
    /// The latest requested season — guards against a slow load painting a season you've left.
    private var requestedSeason: Int?

    init(seriesID: MediaIdentifier, discovery: any Discovery) {
        self.seriesID = seriesID
        self.discovery = discovery
    }

    func load(season: Int) async {
        requestedSeason = season
        // Keep the current season's episodes on screen while the next loads (no ProgressView flash
        // / jarring swap when flicking through the season tabs); only show loading on first paint.
        if case .loaded = state {} else { state = .loading }
        do {
            let episodes = try await discovery.episodes(seriesID: seriesID.id, season: season)
            guard requestedSeason == season else { return }   // a newer season was requested — drop this
            state = episodes.isEmpty ? .empty : .loaded(episodes)
        } catch {
            guard requestedSeason == season else { return }
            state = .failed(DenErrorCopy.message(for: error))
        }
    }
}

/// One season's episodes — list + play + up-next (M3-05 / UX-05). Reused by the pushed
/// `SeriesEpisodesView` (deep link) and inline under the season tabs on a series Detail page, so
/// it brings no scroll container of its own; the host provides the scrolling. Reloads when
/// `season` changes (the Detail tabs switch it).
struct SeasonEpisodeList: View {
    let seriesID: MediaIdentifier
    let season: Int
    /// The series (for Continue Watching display); nil on a deep-linked season screen.
    var seriesItem: MediaItem?
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @State private var model: SeriesEpisodesModel?
    @State private var resolving: Int?
    /// Resolved for the active profile before an episode action can launch. A switch invalidates its runtime fence
    /// synchronously, so a row retained by navigation cannot play or enqueue under the next viewer.
    @State private var policyDecision: ProfilePolicyDecision?
    /// The transient notice ("no source", "airs on…"). Owned by the SCREEN, not by this list: the list is
    /// scrolling content, so a toast overlaid on it sits at the top of the CONTENT and scrolls out of sight.
    /// Pressing Play on the last episode of a long season then looked like nothing happened at all.
    @Binding var notice: String?
    /// Per-episode resolved sources, filled lazily as rows are rested on. The full ranked list, not just
    /// the badge's metadata: `play` used to re-fire the identical `/stream` query the dwell had already
    /// made and discarded, so pressing a row you'd rested on paid a second round-trip and a spinner before
    /// the player even started. It also gives "Start download" the URL it needs.
    @State private var episodeSources: [TMDBID: [RankedStream]] = [:]
    /// A refused fresh rebuild is not an empty verdict. Keep the old badge/list and put an actionable Retry beside
    /// the exact episode instead of making a transient toast the remote's only route back.
    @State private var limitedRefresh: TMDBID?

    var body: some View {
        Group {
            if let model {
                LoadableView(state: model.state, emptyMessage: "No episodes for this season.") {
                    Task { await model.load(season: season) }
                } content: { episodes in
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(episodes) { episode in
                            episodeRow(episode)
                            if limitedRefresh == episode.id { limitedRefreshNotice(episode) }
                        }
                    }
                }
            } else {
                ProgressView()
                    .accessibilityLabel("Loading")
            }
        }
        .accessibilityIdentifier("season_episodes_list")
        .task(id: season) {
            // One model for the series, reused across season switches (tapping a season tab), so its
            // loaded episodes stay on screen while the next season loads (no reset-to-loading flash).
            let model = self.model ?? SeriesEpisodesModel(seriesID: seriesID, discovery: app.discovery)
            self.model = model
            await model.load(season: season)
        }
        .task(id: app.activeProfile.identity) {
            policyDecision = nil
            episodeSources = [:]
            limitedRefresh = nil
            let decision = await app.contentPolicyDecision(seriesID)
            decision.commit { policyDecision = decision }
        }
    }

    /// Resolve an episode's sources once and keep the best one's metadata (skips already-resolved and
    /// not-yet-aired episodes). A CONFIRMED empty caches a blank so a stream-less episode isn't re-resolved
    /// every time its row reappears.
    ///
    /// Only a confirmed one. `sources(for:)` flattens every outcome to an array, so an addon that timed out
    /// or was briefly unreachable returned `[]` and got cached as "this episode has nothing" for the life of
    /// the screen — after which Play refused with "No source found" while the Sources screen, which asks
    /// again and keeps the reason, listed the streams perfectly well. Asking WITH the reason is the fix:
    /// a transient answer is not cached, so the next dwell or press re-asks.
    private func resolveSources(_ episode: Episode) async {
        guard let decision = policyDecision, decision.allows else { return }
        guard episodeSources[episode.id] == nil else { return }
        guard episode.airWindow().resolves else { return }
        let availability = app.availability; let authority = availability.captureAuthority()
        guard let resolution = await decision.resolved({
            await app.sources.resolveSources(for: seriesID, season: episode.seasonNumber,
                                             episode: episode.episodeNumber)
        }) else { return }
        switch resolution {
        case .streams(let resolved, _):
            episodeSources[episode.id] = resolved
            heal(episode, resolved, availability: availability, authority: authority)
        case .noSources, .onlyCinemaRecordings, .notOnIMDb, .noStreamAddons:
            episodeSources[episode.id] = []   // a real answer: there is nothing to play
        case .unreachable, .cancelled, .degraded, .sourcesUnanswered, .refreshLimited, .updateRequired:
            break                              // couldn't ask — leave it unresolved and try again later
        }
    }
    /// An episode the list found streams for heals its series' poster if that is the episode it asks about
    /// (`AppModel.availabilityEpisode`), as opening a film's page does.
    private func heal(_ episode: Episode, _ streams: [RankedStream], availability: StreamAvailability, authority: TitleAvailability.AuthorityToken) {
        guard !streams.isEmpty else { return }
        availability.confirm(seriesID, episode: EpisodeCoord(season: episode.seasonNumber, episode: episode.episodeNumber),
                             available: true, authority: authority)
    }
    /// "Check for sources again": forget this episode's answer and ask past every cache (`recheckSources`), so an
    /// episode out earlier than TMDB says, or a list that was empty minutes ago, can be found now. The row's badge
    /// follows the answer, and the notice says what came back.
    private func recheck(_ episode: Episode) {
        guard resolving == nil, let decision = policyDecision, decision.allows else { return }
        resolving = episode.episodeNumber
        limitedRefresh = nil
        let sources = app.sources
        let availability = app.availability; let authority = availability.captureAuthority()
        Task {
            defer { resolving = nil }
            guard let resolution = await decision.resolved({
                await sources.recheckSources(for: seriesID, season: episode.seasonNumber,
                                             episode: episode.episodeNumber)
            }) else { return }
            switch resolution {
            case .streams(let found, _):
                episodeSources[episode.id] = found
                heal(episode, found, availability: availability, authority: authority)
                notice = found.count == 1 ? "Found 1 source." : "Found \(found.count) sources."
            case .noSources, .onlyCinemaRecordings, .notOnIMDb, .noStreamAddons:
                episodeSources[episode.id] = []
                notice = resolution.playNotice(noSource: "Still nothing for this episode.",
                                               airWindow: episode.airWindow())
            case .unreachable, .degraded, .sourcesUnanswered, .updateRequired:
                notice = resolution.playNotice(noSource: "Still nothing for this episode.")
            case .cancelled:
                break
            case .refreshLimited:
                limitedRefresh = episode.id
                notice = String(localized: "The source service is limiting new checks. Previous results are still shown; retry shortly.")
            }
        }
    }
    @ViewBuilder
    private func limitedRefreshNotice(_ episode: Episode) -> some View {
        Button { recheck(episode) } label: {
            HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath").accessibilityHidden(true)
                Text("The source service is limiting new checks. Previous results are still shown; retry shortly.")
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 12)
                Text("Retry").fontWeight(.semibold)
            }
            .font(.callout)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .accessibilityHint("Checks the source service again")
        .accessibilityIdentifier("episode_source_refresh_limited_\(episode.episodeNumber)")
    }
    /// One episode's row. Split out of the list so its per-episode lookups don't sit inline in the
    /// `ForEach` builder, where they defeated overload resolution (and the type-checker's patience).
    @ViewBuilder
    private func episodeRow(_ episode: Episode) -> some View {
                let coord = (season: episode.seasonNumber, number: episode.episodeNumber)
                let fraction = app.episodeProgress.fraction(series: seriesID, season: coord.season,
                                                            episode: coord.number)
                let isWatched = app.episodeProgress.isWatched(series: seriesID, season: coord.season,
                                                              episode: coord.number)
                let best = bestStream(episode)
                EpisodeRow(episode: episode,
                           stillURL: app.images.still(episode.stillPath, .w300),
                           progress: fraction,
                           watched: isWatched,
                           quality: best?.metadata,
                           needsPreparation: best?.stream.sourceControl?.primaryAction == .prepare,
                           downloading: app.canManageDownloads
                               && app.downloads.isDownloading(seriesID, season: coord.season,
                                                              episode: coord.number),
                           resolving: resolving == episode.episodeNumber,
                           play: {
                               // The iPhone Remote can deliver a second Select while SwiftUI is still
                               // scheduling the first action. Claim the row synchronously, before creating
                               // the Task, so two source resolutions cannot race two player presentations.
                               guard resolving == nil, let decision = policyDecision, decision.allows else { return }
                               resolving = episode.episodeNumber
                               let traceID = String(UUID().uuidString.prefix(8))
                               DenLog.shared.notice(.player, "play[\(traceID)] episode row activated: "
                                                    + "S\(episode.seasonNumber)E\(episode.episodeNumber)")
                               let progress = app.episodeProgress
                               Task { await play(episode, decision: decision, progress: progress,
                                                 traceID: traceID) }
                           },
                           setWatched: { watched in
                               app.episodeProgress.markEpisode(
                                series: seriesID, season: episode.seasonNumber,
                                episode: episode.episodeNumber, watched: watched,
                                seriesItem: seriesItem, stillPath: episode.stillPath)
                           },
                           // Resolve sources only when the row is rested on (dwell-gated inside
                           // EpisodeRow), cached so re-focusing doesn't re-hit the addon.
                           onResolve: { await resolveSources(episode) },
                           onShowSources: episode.airWindow().resolves ? {
                               router.push(SourcesRoute(identifier: seriesID,
                                                        season: episode.seasonNumber,
                                                        episode: episode.episodeNumber))
                           } : nil,
                           onRecheck: episode.airWindow().resolves ? { recheck(episode) } : nil,
                           onPrime: app.canManageDownloads ? { prime(episode) } : nil)
    }

    private func bestStream(_ episode: Episode) -> RankedStream? {
        QualityBadge.bestStream(episodeSources[episode.id], original: seriesItem?.originalLanguage,
                                preferred: app.preferences.preferredAudioLanguage)
    }

    private func prime(_ episode: Episode) {
        guard app.canManageDownloads, let decision = policyDecision, decision.allows else { return }
        notice = DownloadQueue.startedNotice
        episodeSources[episode.id] = nil
        let downloads = app.downloads
        Task {
            guard decision.allows else { return }
            let state = await downloads.startDurable(
                seriesID, season: episode.seasonNumber, episode: episode.episodeNumber,
                canApply: { decision.allows }
            )
            guard decision.allows else { return }
            if let correction = state.durableStartNotice { notice = correction }
        }
    }

    private func downloadsFirst(_ episode: Episode) -> Bool {
        bestStream(episode)?.stream.sourceControl?.primaryAction == .prepare
    }

    // swiftlint:disable:next function_body_length
    private func play(_ episode: Episode, decision: ProfilePolicyDecision,
                      progress: EpisodeProgressStore, traceID: String) async {
        DenLog.shared.info(.player, "play[\(traceID)] episode task entered")
        // The row's press claimed `resolving` before this task started, so every exit — including the early ones
        // below — must release it; a missed one leaves the spinner up and every other row refusing Play.
        defer { resolving = nil }
        guard decision.subject == seriesID, decision.allows else { return }
        // Airing more than a few days out → tell the user when, don't spin on a source that can't exist.
        // Nearer than that it may already be out on a streaming service, so it resolves like an aired one.
        let window = episode.airWindow()
        guard window.resolves else {
            if let airsOn = window.airsOn { notice = AirWindow.airsNotice(airsOn) }
            return
        }
        // Reuse the dwell's resolution when the row has one — pressing a row you rested on shouldn't
        // re-ask the addons for the same answer. But a press is deliberate, so an EMPTY cached answer is
        // worth one fresh ask before refusing: the dwell may have run while an addon was still waking.
        var sources = episodeSources[episode.id] ?? []
        DenLog.shared.info(.player, "play[\(traceID)] cached source count=\(sources.count)")
        if sources.isEmpty {
            DenLog.shared.info(.player, "play[\(traceID)] resolving sources")
            guard let resolution = await decision.resolved({
                await app.sources.resolveSources(for: seriesID, season: episode.seasonNumber,
                                                 episode: episode.episodeNumber)
            }) else { return }
            guard let fresh = resolution.playable else {
                DenLog.shared.warning(.player, "play[\(traceID)] source resolution had no playable result")
                notice = resolution.playNotice(noSource: "No source found for that episode.", airWindow: window)
                return
            }
            sources = fresh
            episodeSources[episode.id] = fresh
            DenLog.shared.info(.player, "play[\(traceID)] resolved source count=\(fresh.count)")
        }
        guard !sources.isEmpty else { notice = "No source found for that episode."; return }
        let headerMap = sources.proxyHeaderMap
        // Resume a part-watched episode where you left off (its exact saved position); 0 = from the start.
        guard decision.allows else { return }
        let startAt = progress.resumeSeconds(series: seriesID, season: episode.seasonNumber,
                                             episode: episode.episodeNumber, episodeRuntimeMinutes: episode.runtime)
        // Resume on the source you were actually watching, not whatever ranks first today. Resuming a
        // saved position into a DIFFERENT release lands at the wrong scene — releases differ in intro and
        // advert padding, and in length.
        let chosen = progress.chosenStream(series: seriesID, season: episode.seasonNumber,
                                           episode: episode.episodeNumber)
        let ordered = SourcePlaybackEligibility.playableSources(in: progress.prioritizingSourceAffinity(
            sources, series: seriesID, episodeStreamID: chosen
        ))
        guard !ordered.isEmpty else { notice = "No playable source is available for that episode."; return }
        let candidates = ordered.map(\.stream.url)
        guard decision.allows else { return }
        let route = PlayRoute(traceID: traceID, candidates: candidates, startAt: startAt,
                              title: seriesItem?.title,
                              mediaID: seriesID, seasonNumber: episode.seasonNumber,
                              episodeNumber: episode.episodeNumber, seriesItem: seriesItem,
                              episodeStillPath: episode.stillPath,
                              bingeGroup: ordered.first?.stream.behaviorHints.bingeGroup,
                              episodeTitle: episode.name,
                              episodeOverview: episode.overview, airDate: episode.airDate, headers: headerMap,
                              streamLabels: ordered.streamLabelMap, streamMetadata: ordered.streamMetadataMap,
                              streamPresentations: ordered.streamPresentationMap,
                              streamControls: ordered.streamControlMap,
                              hearthPlaybackSources: ordered.hearthPlaybackSourceMap,
                              hearthPlaybackReadiness: ordered.hearthPlaybackReadinessMap,
                              streamBingeGroups: ordered.streamBingeGroupMap,
                              firstSourceIsViewers: chosen != nil,
                              expectedRuntime: PlayRoute.runtimeSeconds(minutes: episode.runtime))
        DenLog.shared.notice(.player, "play[\(traceID)] handing route to router: candidates=\(candidates.count) "
                             + "resume=\(Int(startAt))s")
        router.play(route)
    }
}

/// Season → episode picker as a pushed screen (M3-05, e.g. a `den://season/…` deep link). The
/// series Detail page shows the same list inline under the season tabs.
struct SeriesEpisodesView: View {
    let route: SeasonRoute
    @State private var notice: String?

    var body: some View {
        ScrollView {
            SeasonEpisodeList(seriesID: route.seriesID, season: route.season, notice: $notice)
                .padding(40)
        }
        .navigationTitle("Season \(route.season)")
        .accessibilityIdentifier("season_episodes_screen")
        // OUTSIDE the ScrollView, so the notice is pinned to the screen wherever the list is scrolled to —
        // and outside the screen's accessibility identifier, which otherwise folds the overlay into that
        // one element and hides the notice from VoiceOver (and from the tests) entirely.
        .toast($notice, seconds: 4, accessibilityID: "episode_no_source_notice")
    }
}

/// A flat (non-card) episode row: a large 16:9 still with the episode number badged onto it, the
/// title, and the cleaned description. Focus is a subtle row highlight + lift, not a card.
private struct EpisodeRow: View {
    let episode: Episode
    let stillURL: URL?
    var progress: Double = 0
    var watched = false
    /// Best-quality source metadata for this episode (nil = not resolved yet) — drives the quality badge
    /// on the still.
    var quality: StreamMetadata?
    var needsPreparation = false
    /// A download we started for this episode is in flight.
    var downloading = false
    let resolving: Bool
    let play: () -> Void
    var setWatched: (Bool) -> Void = { _ in }
    /// Resolve this episode's sources for the quality badge — dwell-gated on focus (below) so opening a
    /// season fans out at most the rested-on row's `/stream` query, not one per visible episode at once.
    var onResolve: () async -> Void = {}
    /// Open this episode's sources. A series has no episode detail page, so the long-press menu is the
    /// only route to the per-episode picker — which already exists and already titles itself "S1E3".
    var onShowSources: (() -> Void)?
    /// Ask for this episode's sources again past every cache. nil when the episode is too far from airing to ask.
    var onRecheck: (() -> Void)?
    /// Start the debrid fetching this episode now. nil when it's already ready (or not resolved yet).
    var onPrime: (() -> Void)?
    @FocusState private var focused: Bool
    @Environment(\.locale) private var locale

    /// For an episode not out yet, when it comes out: den-atlas's day and service ("Out Fri 6 Nov on Paramount+"),
    /// else TMDB's date ("Airs Jun 30, 2026"); nil once it's out.
    private var airDateLabel: String? {
        episode.releaseNotice()?.text(locale: locale)
    }

    var body: some View {
        Button(action: play) {
            HStack(spacing: 36) {
                PosterImage(url: stillURL, title: episode.name, aspect: 16.0 / 9.0, targetWidth: 280)
                    .frame(width: 280, height: 158)
                    .overlay(alignment: .topLeading) {
                        Text("\(episode.episodeNumber)")
                            .font(.headline.monospacedDigit().bold())
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: Capsule())
                            .padding(ArtworkFocus.contentInset)
                            .accessibilityLabel("Episode \(episode.episodeNumber)")
                    }
                    .overlay(alignment: .bottom) {
                        // Where you left off (AUD-05), filled end to end once finished.
                        if watched {
                            ProgressView(value: 1).tint(.white).padding(ArtworkFocus.contentInset)
                        } else if progress > 0.02 {
                            ProgressView(value: min(progress, 1)).tint(.white).padding(ArtworkFocus.contentInset)
                                .accessibilityIdentifier("episode_progress_\(episode.episodeNumber)")
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        // What actually separates watched from never-started: a filled bar and no bar at all
                        // both read as an edge on the still from viewing distance. A shape rather than a
                        // colour — Den's palette is warm neutral by design, and its one saturated colour
                        // already means "not aired yet" on these very rows. Small on purpose: the row is
                        // artwork first, and a glyph this size is still unmistakable against a bare still.
                        if watched {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.9))
                                .shadow(radius: 3)
                                .padding(ArtworkFocus.contentInset)
                                // Labelled rather than hidden: the UI tests find the mark by this id.
                                .accessibilityLabel("Watched")
                                .accessibilityIdentifier("episode_watched_\(episode.episodeNumber)")
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        // Best available quality (4K / 1080p, + DV/HDR) so you can spot a 4K episode — or a
                        // 720p-only one — at a glance. Filled lazily as sources resolve.
                        QualityBadge(metadata: quality, showsReadiness: true,
                                     needsPreparation: needsPreparation, downloading: downloading)
                            .padding(ArtworkFocus.contentInset)
                            .accessibilityIdentifier("episode_quality_\(episode.episodeNumber)")
                    }
                    .overlay { if watched { Color.black.opacity(0.35).allowsHitTesting(false) } }
                    .resolvingCover(resolving)
                    // Focus zooms only the still (like the posters/cast) — not the text.
                    .stillFocusLift(focused, scale: 1.12)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(episode.name).font(.title3.bold())
                        Spacer(minLength: 16)
                        // Runtime + release date on one line, e.g. "58 min · Jun 16, 2024" (aired episodes).
                        let meta = [
                            episode.runtime.flatMap { $0 > 0 ? "\($0) min" : nil },
                            episode.airDate.flatMap { $0 <= Date() ? $0.formatted(.dateTime.month(.abbreviated).day().year()) : nil }
                        ].compactMap { $0 }
                        if !meta.isEmpty {
                            Text(meta.joined(separator: " · "))
                                .font(.callout).foregroundStyle(.secondary)
                                .accessibilityIdentifier("episode_meta_\(episode.episodeNumber)")
                        }
                    }
                    if let airDateLabel {
                        // Not out yet (e.g. a weekly-airing season) — show when it drops alongside the
                        // synopsis. Release state is not a spoiler mask: Den's product contract keeps
                        // episode names, stills, and overviews visible for every profile and watch state.
                        Label(airDateLabel, systemImage: "calendar")
                            .font(.callout.weight(.medium)).foregroundStyle(.orange)
                            .accessibilityIdentifier("episode_airdate_\(episode.episodeNumber)")
                    }
                    if !episode.cleanedOverview.isEmpty {
                        Text(episode.cleanedOverview)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(3)
                            .accessibilityIdentifier("episode_overview_\(episode.episodeNumber)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(BareButtonStyle())   // render just the label
        .focusEffectDisabled()            // no system focus plate — the still's zoom is the cue
        .focused($focused)
        // Resolve the quality badge only for the episode the user rests on, at background priority — the
        // badge is cosmetic and must never fan out a `/stream` burst that fights the scroll. A blur or
        // scroll-away flips `focused` and cancels the pending resolve before it fires.
        //
        // A full second, not 400 ms. Browsing a season at reading pace lingers longer than that on rows
        // nobody intends to open, and each one costs a scrape across every indexer. A second still feels
        // instant when you stop on the episode you actually want, and asks for a fraction as much.
        .task(id: focused, priority: .utility) {
            guard focused, quality == nil else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await onResolve()
        }
        .accessibilityIdentifier("episode_\(episode.episodeNumber)")
        .contextMenu {
            // Play-adjacent actions first, state last.
            if let onShowSources {
                Button(action: onShowSources) {
                    Label("Sources", systemImage: "square.stack.3d.up")
                }
            }
            if let onRecheck {
                Button(action: onRecheck) {
                    Label("Check for sources again", systemImage: "arrow.clockwise")
                }
            }
            if let onPrime {
                // Same words as the Sources screen's row action — it is the same action.
                Button(action: onPrime) {
                    Label("Start download", systemImage: "arrow.down.circle")
                }
            }
            Button { setWatched(!watched) } label: {
                Label(watched ? "Mark Unwatched" : "Mark Watched",
                      systemImage: watched ? "arrow.uturn.backward" : "checkmark")
            }
        }
    }
}
