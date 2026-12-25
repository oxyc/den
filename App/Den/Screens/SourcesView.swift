import DenKit
import SwiftUI

protocol SourcesProviding: Sendable {
    func sources(for id: MediaIdentifier) async -> [RankedStream]
    /// Streams for a specific episode (M3-05), resolved via the `tt:S:E` mapping.
    func sources(for id: MediaIdentifier, season: Int, episode: Int) async -> [RankedStream]
    func availability(for id: MediaIdentifier) async -> StreamAvailabilityState
    /// A series' availability at one episode — the one its poster's fade asks about (`SeriesAvailability`).
    func availability(for id: MediaIdentifier, season: Int, episode: Int) async -> StreamAvailabilityState
    /// Resolve *with a reason* — powers the Sources screen's precise empty/error copy.
    func resolveSources(for id: MediaIdentifier) async -> SourcesResolution
    /// Episode-scoped variant (the series Sources screen shows a specific episode's streams).
    func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution
    /// "Check for sources again": resolve past every cache — the coalescer's, the device's HTTP copy, and the
    /// addon's own (den-scout `?fresh=1`) — and keep the answer as the title's (or episode's) current one.
    func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution
    /// A list a decision rests on (a download's search, race, fallback or renewal): one that waits for every source
    /// behind the addons. The other entry points serve a viewer, and may be answered early (`StreamResolver`).
    func resolveSourcesWaitingForAll(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution
    func resolveCinemaRecordings(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution
}

extension SourcesProviding {
    func resolveCinemaRecordings(for id: MediaIdentifier, season: Int?, episode: Int?) async
        -> SourcesResolution {
        if let season { return await resolveSources(for: id, season: season, episode: episode ?? 0) }
        return await resolveSources(for: id)
    }
    /// Default: providers without episode awareness (mock / library) can't tell, so no series is dimmed.
    func availability(for id: MediaIdentifier, season: Int, episode: Int) async -> StreamAvailabilityState {
        .unknown
    }

    /// Default: providers that never answer early (mock / library) resolve as they always do.
    func resolveSourcesWaitingForAll(for id: MediaIdentifier, season: Int?, episode: Int?) async
        -> SourcesResolution {
        if let season { return await resolveSources(for: id, season: season, episode: episode ?? 0) }
        return await resolveSources(for: id)
    }

    /// Default: providers that keep no cache (mock / library) just resolve again.
    func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution {
        if let season { return await resolveSources(for: id, season: season, episode: episode ?? 0) }
        return await resolveSources(for: id)
    }

    /// Default: providers without episode awareness (library/mock) fall back to the title.
    func sources(for id: MediaIdentifier, season: Int, episode: Int) async -> [RankedStream] {
        await sources(for: id)
    }

    /// Default: providers without reason detail (mock / library) map streams → `.streams`, else
    /// `.noSources`. Only `AddonSourcesProvider` distinguishes the addon/IMDb-specific reasons.
    func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
        let streams = await sources(for: id)
        return streams.isEmpty ? .noSources : .streams(streams)
    }

    func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
        let streams = await sources(for: id, season: season, episode: episode)
        return streams.isEmpty ? .noSources : .streams(streams)
    }
}

struct EmptySourcesProvider: SourcesProviding {
    func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
    func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
}

struct MockSourcesProvider: SourcesProviding {
    /// Report every sample as needing a download first (UI tests for the readiness surfaces).
    var uncached = false
    /// Report every sample as one nothing can deliver: `unavailable` with no action (the Play button's
    /// "Not available" state).
    var undeliverable = false
    /// Exercise the contract's terminal client-version state without a network dependency.
    var updateRequired = false

    func availability(for id: MediaIdentifier) async -> StreamAvailabilityState {
        id.mediaType == .movie ? .available : .unknown
    }

    func sources(for id: MediaIdentifier) async -> [RankedStream] {
        func meta(_ res: Resolution, source: String, audio: String? = nil,
                  hdr: Bool = false, dv: Bool = false, codec: VideoCodec = .hevc) -> StreamMetadata {
            var m = StreamMetadata()
            m.resolution = res
            m.sourceLabel = source
            m.audio = audio
            m.isHDR = hdr
            m.isDolbyVision = dv
            m.videoCodec = codec
            m.sizeBytes = res == .uhd4k ? 19_327_352_832 : 2_254_857_830
            return m
        }
        struct Sample { let id: String; let title: String; let metadata: StreamMetadata; let preparationTier: SourceAvailabilityTier }
        let samples: [Sample] = [
            Sample(id: "stream-0", title: "Sample A",
                   metadata: meta(.uhd4k, source: "REMUX", audio: "Atmos", hdr: true, dv: true), preparationTier: .fair),
            Sample(id: "stream-1", title: "Sample B",
                   metadata: meta(.uhd4k, source: "WEB-DL", audio: "DTS:X", hdr: true), preparationTier: .strong),
            Sample(id: "stream-2", title: "Sample C",
                   metadata: meta(.fullHD1080, source: "BluRay", codec: .h264), preparationTier: .weak),
        ]
        return samples.map { sample in
            RankedStream(
                stream: AddonStream(id: sample.id, url: URL(string: "https://cdn.example/\(sample.id).mkv")!,
                                    title: sample.title, behaviorHints: .none, serverMetadata: sample.metadata,
                                    presentation: undeliverable
                                        ? SourcePresentation(name: sample.title, description: "Not available yet")
                                        : uncached
                                        ? SourcePresentation(name: sample.title, description: "Downloads first")
                                        : SourcePresentation(
                                            name: sample.title, description: sample.id == "stream-0"
                                                ? "Ready to play\nA long localized readiness explanation that remains readable across the room"
                                                : "Available"),
                                    sourceControl: undeliverable
                                        ? SourceControl(
                                            sourceOptionID: "src_\(sample.id)", readiness: .unavailable, actions: [])
                                        : uncached
                                        ? SourceControl(
                                            sourceOptionID: "src_\(sample.id)", readiness: .unavailable,
                                            actions: [.prepare], availabilityTier: sample.preparationTier)
                                        : SourceControl(
                                            sourceOptionID: "src_\(sample.id)", readiness: .ready,
                                            actions: [.play])),
                metadata: sample.metadata)
        }
    }

    func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
        updateRequired ? .updateRequired : .streams(await sources(for: id))
    }

    func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
        await resolveSources(for: id)
    }
}

/// Why the Sources screen is showing an empty state — drives the precise copy/CTA (an addon-less
/// setup, a title not on IMDb, or addons that found nothing are three different messages).
enum SourcesEmptyReason: Sendable {
    case noStreamAddons, notOnIMDb, noSources, updateRequired

    var title: String {
        switch self {
        case .noStreamAddons: return "No stream plugins"
        case .notOnIMDb: return "Not on IMDb yet"
        case .noSources: return "No sources found"
        case .updateRequired: return "Update Required"
        }
    }

    var message: String {
        switch self {
        case .noStreamAddons:
            return "Add a stream plugin to find sources for this title."
        case .notOnIMDb:
            // The real, non-obvious reason — stream plugins look titles up by IMDb id.
            return "This title has no IMDb id on TMDB yet, so stream plugins (which look up titles by "
                + "IMDb id) can’t find sources. It usually appears once the title is linked on IMDb."
        case .noSources:
            return "Your stream plugins returned nothing for this title — it may not be available yet."
        case .updateRequired:
            return SourcesNotice.updateRequired
        }
    }

    /// Settings destination for the CTA, or nil for an informational-only empty state.
    var settingsRoute: SettingsRoute? {
        switch self {
        case .noStreamAddons, .noSources: return .plugins
        case .notOnIMDb, .updateRequired: return nil
        }
    }

    var actionLabel: String? {
        switch self {
        case .noStreamAddons: return "Open Plugins"
        case .noSources: return "Manage Plugins"
        case .notOnIMDb, .updateRequired: return nil
        }
    }
}

/// What a Sources lookup answers to: the profile and the add-on set it was made under.
private struct SourcesAuthority: Equatable {
    let profile: ProfileIdentity
    let addons: Int
}

/// The Sources screen (M3-04) — the **secondary**, de-emphasized manual override.
/// Auto-pick is the top-ranked row; badges show ready ☁️ / resolution / codec / HDR-DV.
/// No on-screen Back: every state has focusable content, so Menu/Back pops to
/// Detail (an empty screen with nothing focusable would bounce focus to the tab bar).
struct SourcesView: View {
    let identifier: MediaIdentifier
    /// For a series, the episode whose streams to show (a series has no title-level streams). nil = movie.
    var season: Int?
    var episode: Int?
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.networkOnline) private var networkOnline
    @State private var model: SourcesModel?
    @State private var notice: String?
    /// The title's own language, for telling a dub from the real thing. Fetched here rather than passed
    /// in: the screen is reached from several places, and only TMDB knows it.
    @State private var originalLanguage: String?
    /// Title + poster for a download this screen starts, so the queue's own surfaces can render it without
    /// a second metadata round-trip. From the same detail fetch as the language above.
    @State private var titleText: String?
    @State private var posterPath: String?
    /// For a movie's resume fallback on records older than an exact saved position (`resumeStart`).
    @State private var runtime: Int?
    @State private var policyDecision: ProfilePolicyDecision?

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                LoadingView()
            }
        }
        .navigationTitle(season != nil ? "Sources · S\(season!)E\(episode ?? 0)" : "Sources")
        .accessibilityIdentifier("sources_screen")
        .toast($notice, seconds: 4, accessibilityID: "sources_prime_notice")
        // den-core's one automatic retry belongs to the lookup on this screen, and only to a real reconnection.
        .onChange(of: networkOnline) { wasOnline, isOnline in
            if isOnline, !wasOnline { model?.connectivityRestored() }
        }
        // Announced once, as the wait turns slow — never as a ticking count.
        .onChange(of: model?.wait) { _, phase in
            if phase == .slow { AccessibilityNotification.Announcement(SourcesModel.slowMessage).post() }
        }
        // A profile or add-on change ends this screen's lookup: the old one is cancelled and can't publish.
        .task(id: SourcesAuthority(profile: app.activeProfile.identity, addons: app.addonRevision)) {
            model?.cancel()
            policyDecision = nil
            model = nil
            let decision = await app.contentPolicyDecision(identifier)
            guard decision.commit({ policyDecision = decision }) else { return }
            let next = SourcesModel(id: identifier, season: season, episode: episode, provider: app.sources)
            let availability = app.availability
            let authority = availability.captureAuthority()
            model = next
            await next.load()
            guard decision.allows else { return }
            // An authoritative list heals the poster's fade, for a film or the series' episode shown here.
            if case .loaded(let found) = next.state, !found.isEmpty {
                let coord = season.map { EpisodeCoord(season: $0, episode: episode ?? 0) }
                availability.confirm(identifier, episode: coord, available: true, authority: authority)
            }
            await loadOriginalLanguage()
        }
    }

    /// The title's own language, for telling a dub from the real thing. Fetched AFTER the sources so the
    /// list never waits on it; until it arrives nothing can be judged a dub, which is the honest state —
    /// a verdict needs something to be a dub of.
    private func loadOriginalLanguage() async {
        guard originalLanguage == nil else { return }
        guard let detail = try? await app.discovery.detail(identifier).detail else { return }
        originalLanguage = detail.originalLanguage
        runtime = detail.runtime
    }

    /// Where the viewer left off, as every other Play resumes. Picking a release by hand, often to leave one
    /// that would not start, is still continuing the same episode or film; without this the new source opened
    /// at 0:00.
    private var resumeAt: TimeInterval {
        if let season, let episode {
            return app.episodeProgress.resumeSeconds(series: identifier, season: season, episode: episode)
        }
        return app.library.resumeStart(for: identifier, runtimeMinutes: runtime)
    }

    /// Ready sources first, then the addon's own order, grouped by resolution tier.
    private func tiers(of sources: [RankedStream]) -> [StreamTier<RankedStream>] {
        let readyFirst = sources.enumerated().sorted { lhs, rhs in
            let slow = (!sourceIsReady(lhs.element), !sourceIsReady(rhs.element))
            return slow.0 == slow.1 ? lhs.offset < rhs.offset : !slow.0
        }.map(\.element)
        return StreamGrouping.byTier(readyFirst) { $0.metadata.resolution }
    }

    private func sourceIsReady(_ ranked: RankedStream) -> Bool {
        ranked.stream.sourceControl.map { $0.readiness == .ready } ?? true
    }

    /// Whether this release will play in a language the viewer wants. Needs the title's own language,
    /// which only TMDB knows, so it stays here rather than in the row.
    private func verdict(for ranked: RankedStream) -> AudioVerdict {
        AudioJudgement.verdict(for: ranked.metadata, original: originalLanguage,
                               preferred: app.preferences.preferredAudioLanguage)
    }

    private func prime(_ ranked: RankedStream, among _: [RankedStream]) {
        guard app.canManageDownloads, let decision = policyDecision, decision.allows else { return }
        notice = DownloadQueue.startedNotice
        let downloads = app.downloads
        Task {
            guard decision.allows else { return }
            let state = await downloads.startDurable(
                identifier, season: season, episode: episode, canApply: { decision.allows }
            )
            if decision.allows, let correction = state.durableStartNotice { notice = correction }
        }
    }

    /// A stale or short list says so above the rows, in the same quiet line as the "nothing is ready" note.
    @ViewBuilder
    private func caveatNote(_ caveat: StreamListCaveat) -> some View {
        if let note = SourcesModel.caveatNote(caveat) {
            Text(note)
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 28).padding(.top, 8)
                .accessibilityIdentifier("sources_caveat")
        }
    }

    /// A refresh of the rows on screen: still waiting past the usual time, or failed while the rows stay. The
    /// Retry is its own button below the text, so its label inverts on focus like every other row.
    @ViewBuilder
    private func refreshNote(_ model: SourcesModel) -> some View {
        if model.wait == .slow {
            Text(SourcesModel.slowMessage)
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 28).padding(.top, 8)
                .accessibilityIdentifier("sources_refresh_slow")
        } else if let failure = model.refreshFailure {
            Text(failure)
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 28).padding(.top, 8)
                .accessibilityIdentifier("sources_refresh_failure")
            Button("Retry") { Task { await model.load() } }
                .padding(.horizontal, 28)
                .accessibilityIdentifier("sources_refresh_retry")
        }
    }

    @ViewBuilder
    // swiftlint:disable:next function_body_length
    private func content(_ model: SourcesModel) -> some View {
        // Shared loading/empty/error chrome (UI-04) — every state stays focusable so Menu/Back
        // pops to Detail instead of bouncing focus to the tab bar.
        LoadableView(
            state: model.state,
            emptyTitle: model.emptyReason.title,
            emptyMessage: model.emptyReason.message,
            emptyActionLabel: model.emptyReason.actionLabel,
            emptyAction: model.emptyReason.settingsRoute.map { route in { router.openSettings(route) } },
            retry: { Task { await model.load() } },
            // The model owns recovery: den-core allows one jittered retry on reconnection, not one per signal.
            retryableFailure: false,
            loadingContent: model.wait == .slow
                ? AnyView(LoadingView(message: SourcesModel.slowMessage)
                    .accessibilityIdentifier("sources_slow"))
                : nil,
            content: { sources in
                // Two-tier drill-down (VX-06): the addon's ranked union grouped under resolution-tier
                // headers (4K → 1080p → 720p → SD → Other), rank order kept inside each tier (Den never
                // re-ranks on-device). The overall top-ranked stream keeps the "Best Pick" badge wherever
                // it lands, so auto-pick stays the obvious default.
                // Ready sources first WITHIN each tier — the addon's rank order is otherwise preserved
                // (Den never re-ranks across tiers). Without this the dim reads backwards: a tier of
                // dimmed 4K sits above bright 1080p, and every surface that assumes "ready ranks first"
                // is relying on a server-side convention this app doesn't enforce.
                let groups = tiers(of: sources)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        // A per-row chip can't say "and so is every other one" — when nothing here is
                        // ready, that's the whole answer, and it belongs above the list. Plain text in the
                        // scroll body, not a boxed section (a plated Text row reads as a tappable pill).
                        if sources.allSatisfy({ !sourceIsReady($0) }) {
                            Text(app.canManageDownloads
                                 && sources.contains(where: { $0.stream.sourceControl?.primaryAction == .prepare })
                                 ? "Nothing here is ready yet. Select an available source to prepare it."
                                 : "Nothing here is ready yet.")
                                .font(.callout).foregroundStyle(.secondary)
                                .padding(.horizontal, 28).padding(.top, 8)
                                .accessibilityIdentifier("sources_all_uncached")
                        }
                        refreshNote(model)
                        caveatNote(model.caveat)
                        ForEach(groups) { group in
                            StreamTierHeader(tier: group.tier, count: group.items.count)
                            ForEach(group.items, id: \.id) { ranked in
                                let sourceControl = ranked.stream.sourceControl?
                                    .gatedForPreparationJobs(owned: app.canManageDownloads)
                                // Badge the single top-ranked stream (by value, not id — the same release
                                // arrives from several trackers under one id, and only the actual top row
                                // should carry the badge).
                                StreamRow(metadata: ranked.metadata, audioVerdict: verdict(for: ranked),
                                          filename: ranked.stream.title,
                                          streamIdentity: DeadStreamStore.identity(ranked),
                                          presentation: ranked.stream.presentation,
                                          sourceControl: sourceControl,
                                          isBestPick: ranked == sources.first,
                                          onPrime: app.canManageDownloads
                                              ? { prime(ranked, among: sources) } : nil,
                                          onSelect: {
                                              if let control = sourceControl {
                                                  switch control.primaryAction {
                                                  case .prepare:
                                                      prime(ranked, among: sources)
                                                      return
                                                  case nil:
                                                      return
                                                  case .play:
                                                      break
                                                  }
                                              }
                                              // Play this stream; remaining lower-ranked streams are
                                              // fallbacks if it fails (CC-06).
                                              // Dropped by URL, not `id`: an addon numbers its streams
                                              // from zero per response, so with two stream addons the ids
                                              // collide and this stopped at whichever release happened to
                                              // share the tapped row's number — playing a source the
                                              // viewer didn't choose.
                                              let urls = SourcePlaybackEligibility.candidates(
                                                  in: sources, selected: ranked)
                                              guard !urls.isEmpty else { return }
                                              router.play(PlayRoute(candidates: urls,
                                                                    startAt: resumeAt,
                                                                    mediaID: identifier,
                                                                    seasonNumber: season,
                                                                    episodeNumber: episode,
                                                                    bingeGroup: ranked.stream.behaviorHints.bingeGroup,
                                                                    headers: sources.proxyHeaderMap,
                                                                    streamLabels: sources.streamLabelMap,
                                                                    streamMetadata: sources.streamMetadataMap,
                                                                    streamPresentations: sources.streamPresentationMap,
                                                                    streamControls: sources.streamControlMap,
                                                                    hearthPlaybackSources: sources.hearthPlaybackSourceMap,
                                                                    hearthPlaybackReadiness: sources.hearthPlaybackReadinessMap,
                                                                    streamBingeGroups: sources.streamBingeGroupMap,
                                                                    firstSourceIsViewers: true))
                                          })
                                .accessibilityIdentifier("source_\(ranked.id)")
                            }
                        }
                    }
                    .padding(.horizontal, 40)
                    .padding(.vertical, 24)
                }
                .scrollClipDisabled()
                .accessibilityIdentifier("sources_list")
            }
        )
    }
}
