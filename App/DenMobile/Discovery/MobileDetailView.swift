import DenKit
import DenLibraryClient
import Nuke
import SwiftUI
// swiftlint:disable file_length

enum MobileDetailPlaybackPresentation {
    struct PrimaryAction: Equatable {
        let title: String
        let isEnabled: Bool
        let accessibilityHint: String
    }

    struct SeasonSeenAction: Equatable {
        let isSeen: Bool
        let symbol: String
        let accessibilityLabel: String
    }

    static func primaryAction(
        mediaType: MediaType, selectedEpisode: EpisodeCoord?, isResolving: Bool,
        isResuming: Bool = false
    ) -> PrimaryAction {
        let isWaitingForEpisode = mediaType == .tv && selectedEpisode == nil
        return PrimaryAction(
            title: isResuming ? "Resume" : "Play",
            isEnabled: !isWaitingForEpisode && !isResolving,
            accessibilityHint: isWaitingForEpisode
                ? "Available when the next episode is ready"
                : "Finds releases to play on this iPhone or iPad"
        )
    }

    static func seasonSeenAction(progress: [Double]) -> SeasonSeenAction {
        let isSeen = !progress.isEmpty && progress.allSatisfy { $0 >= LibraryRecord.watchedThreshold }
        return SeasonSeenAction(
            isSeen: isSeen,
            symbol: isSeen ? "eye.fill" : "checkmark",
            accessibilityLabel: isSeen ? "Mark Season Unwatched" : "Mark Season Seen"
        )
    }

    static func remoteEpisode(season: Int?, episode: Int?) -> EpisodeCoord? {
        guard let season, let episode else { return nil }
        return EpisodeCoord(season: season, episode: episode)
    }
}

enum MobileDetailAdmission {
    static let initialOptionalRows = 2
    static let optionalRowStep = 2
    static let initialEpisodes = 6
    static let episodeStep = 6

    static func next(_ current: Int, total: Int, step: Int) -> Int {
        min(total, current + step)
    }
}

struct MobileDetailPageFence {
    private(set) var generation = 0
    mutating func begin() -> Int { generation }
    mutating func invalidate() { generation &+= 1 }
    func accepts(_ token: Int, contextIsCurrent: Bool, cancelled: Bool) -> Bool {
        token == generation && contextIsCurrent && !cancelled
    }
}

enum MobileDetailAuthority {
    static func resolvedRegion(explicit: String?, locale: Locale = .current) -> String {
        (explicit ?? locale.region?.identifier ?? "US").uppercased()
    }
}

enum MobileDetailPresentationCoverage {
    static func activity(
        base: MobilePresentationActivity, modalPresented: Bool
    ) -> MobilePresentationActivity {
        MobilePresentationActivity(
            destinationSelected: base.destinationSelected,
            routeVisible: base.routeVisible,
            sceneActive: base.sceneActive,
            playerCovered: base.playerCovered || modalPresented
        )
    }
}

struct MobileDetailNativePlaybackLifecycle: ViewModifier {
    let coordinator: MobileNativePlaybackCoordinator
    let activity: MobilePresentationActivity

    func body(content: Content) -> some View {
        content
            .task(id: activity.allowsWork) {
                if !activity.allowsWork { coordinator.cancelPresentationRequest() }
            }
            .onDisappear { coordinator.cancelPresentationRequest() }
    }
}

struct MobileDetailAtlasSnapshot: Equatable {
    let key: String
    let shelves: [DiscoveryShelf]
    let moreLikeThisCursor: MoreLikeThisPage.Cursor?
    let failures: [MobileDetailLaneFailure]

    init(
        key: String, shelves: [DiscoveryShelf], moreLikeThisCursor: MoreLikeThisPage.Cursor? = nil,
        failures: [MobileDetailLaneFailure] = []
    ) {
        self.key = key
        self.shelves = shelves
        self.moreLikeThisCursor = moreLikeThisCursor
        self.failures = failures
    }

    func shelves(for currentKey: String) -> [DiscoveryShelf] { key == currentKey ? shelves : [] }

    static func accepting(
        _ content: MobileDetailAtlasContent, requestedKey: String, currentKey: String
    ) -> MobileDetailAtlasSnapshot? {
        guard requestedKey == currentKey else { return nil }
        return MobileDetailAtlasSnapshot(
            key: requestedKey, shelves: content.shelves,
            moreLikeThisCursor: content.moreLikeThisCursor, failures: content.failures
        )
    }

    /// Whether the title's own TMDB recommendations stand in as More Like This. Only once atlas's rows for this key
    /// are in and hold none (no atlas): shown while they load, they were swapped for atlas's row moments later — a
    /// different list in a different place on the page. `atlasExpected` is false where atlas is never asked.
    static func showsFallback(_ snapshot: MobileDetailAtlasSnapshot?, currentKey: String,
                              atlasExpected: Bool) -> Bool {
        guard atlasExpected else { return true }
        guard let snapshot, snapshot.key == currentKey else { return false }
        return !snapshot.shelves.contains { $0.id == "atlas-similar" }
    }
}

// The native detail composition deliberately keeps its adaptive sections together; playback remains a separate
// model/shared-session capability rather than adding another screen coordinator.
// swiftlint:disable:next type_body_length
struct MobileDetailView: View {
    let state: MobileAppState
    let library: LibraryModel
    let item: MediaItem
    let allowsDiscovery: Bool
    let context: MobileContentContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.mobileRouter) private var router
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var model = MobileDetailModel()
    @State private var playback = MobilePlaybackModel()
    @State private var downloads = MobileDownloadCoordinator()
    @State private var episodePresentation = MobileEpisodePresentation()
    @State private var selectedEpisode: EpisodeCoord?
    @State private var confirmsSeriesReset = false
    @State private var pendingWatchlist: Bool?
    @State private var pendingSeen: Bool?
    @State private var isSavingWatchlist = false
    @State private var isSavingSeen = false
    @State private var showsContentWarnings = false
    @State private var showsSourceBrowser = false
    @State private var cinemaOnly = false
    @State private var atlasSnapshot: MobileDetailAtlasSnapshot?
    @State private var atlasRetryRevision = 0
    @State private var airingStanding: SeriesAiring.Standing?
    @State private var titlePresentation: MobileDetailPresentation?
    @State private var deniedPresentationKey: String?
    @State private var approvesTitle = false
    @State private var retryablePresentationKey: String?
    @State private var presentationRetry = 0
    @State private var mutationOutcome: MobileTitleMutationOutcome?
    @State private var detailArtworkPrefetcher = ImagePrefetcher(
        destination: .diskCache, maxConcurrentRequestCount: 4
    )

    private let images = TMDBImage()
    private var nativePlayback: MobileNativePlaybackCoordinator { state.nativePlayback }

    init(
        state: MobileAppState, library: LibraryModel, item: MediaItem,
        allowsDiscovery: Bool, context: MobileContentContext, initialEpisode: EpisodeCoord? = nil
    ) {
        self.state = state
        self.library = library
        self.item = item
        self.allowsDiscovery = allowsDiscovery
        self.context = context
        _selectedEpisode = State(initialValue: initialEpisode)
        _titlePresentation = State(initialValue: MobileDetailPresentation(item: item, library: library))
    }

    var body: some View {
        Group {
            if !isCurrentContext {
                profileChanged
            } else if currentTitlePresentation != nil {
                currentDetail
            } else if deniedPresentationKey == presentationAuthorityKey {
                policyRestricted
            } else if retryablePresentationKey == presentationAuthorityKey {
                policyUnavailable
            } else {
                presentationLoading
            }
        }
        .environment(\.mobilePresentationActivity, detailPresentationActivity)
        .background(MobileTheme.background)
        .performanceRoute(.title)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mobile_detail")
        .toolbar(.hidden, for: .navigationBar)
        .modifier(MobileDetailNativePlaybackLifecycle(
            coordinator: nativePlayback, activity: presentationActivity
        ))
        .task(id: presentationRequestKey) {
            await reconcileTitlePresentation()
        }
        .onChange(of: presentationIdentityKey) { _, _ in
            mutationOutcome?.retire()
            mutationOutcome = nil
            resetRetainedPresentation()
        }
        .onChange(of: presentationAuthorityKey) { _, _ in
            mutationOutcome?.retire()
            mutationOutcome = nil
        }
        .onAppear { auditPresentationState() }
        .onChange(of: detailPresentationAuditValue) { _, _ in auditPresentationState() }
        .onDisappear {
            model.invalidate()
            playback.invalidate()
            downloads.invalidate()
            detailArtworkPrefetcher.stopPrefetching()
            mutationOutcome?.retire()
            mutationOutcome = nil
        }
        .onChange(of: detailPresentationActivity.allowsWork) { _, active in
            guard !active else { return }
            model.invalidate()
            detailArtworkPrefetcher.stopPrefetching()
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            guard !active else { return }
            playback.invalidate()
            downloads.invalidate()
        }
        .sheet(isPresented: sourcePickerPresented) {
            MobileSourcePicker(
                sources: nativePlayback.choices,
                isLoading: nativePlayback.phase == .resolving,
                wait: nativePlayback.sourceWait,
                episodes: sourcePickerEpisodes,
                selectedEpisode: selectedEpisode,
                onSelectEpisode: selectEpisodeForSources,
                notice: nativePlayback.sourceNotice,
                onRetry: retrySourceRefresh
            ) { source in
                Task {
                    await nativePlayback.choose(source)
                    showsSourceBrowser = false
                }
            }
        }
        .sheet(isPresented: warningsPresented) {
            MobileContentWarningsSheet(warnings: model.warnings)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog("Mark every episode unwatched?", isPresented: seriesResetPresented) {
            Button("Unwatch All Episodes", role: .destructive) { setSeriesWatched(false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears progress for this series on every linked Den device.")
        }
        .alert("Only cinema recordings so far", isPresented: Binding(
            get: { nativePlayback.cinemaRecoveryAvailable },
            set: { if !$0 { nativePlayback.dismissCinemaRecovery() } }
        )) {
            Button("Cancel", role: .cancel) { nativePlayback.dismissCinemaRecovery() }
            Button("Play anyway") {
                nativePlayback.dismissCinemaRecovery()
                beginNativePlayback(automaticallyChoose: true, allowCinemaRecordings: true)
            }
        } message: {
            Text("Camera and telesync copies have poor picture and sound. You can wait for a proper release or play the best one now.")
        }
        .mobileTitleMutationAlert(mutationOutcome, locale: locale)
    }

    private var profileChanged: some View {
        ContentUnavailableView(
            "Profile changed",
            systemImage: "person.crop.circle.badge.exclamationmark",
            description: Text("Return to Home to view titles for the active profile.")
        )
    }

    private var presentationLoading: some View {
        ContentUnavailableView {
            Label("Checking content policy", systemImage: "lock.shield")
        } description: {
            Text("Den is confirming that this title is available to the active profile.")
        }
        .overlay(alignment: .bottom) {
            ProgressView().padding(.bottom, 44).accessibilityLabel("Checking content policy")
        }
        .accessibilityIdentifier("mobile_detail_policy_checking")
    }

    private var policyRestricted: some View {
        ContentUnavailableView {
            Label("Blocked by parental controls", systemImage: "lock.fill")
        } description: {
            Text("This title isn’t available under the active profile’s content policy.")
        } actions: {
            if let session = state.pairedLibrarySession, session.canApproveKidTitles,
               let kid = session.activeProfile {
                Button("Enter Owner PIN") { approvesTitle = true }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("mobile_detail_policy_owner_pin")
                    .sheet(isPresented: $approvesTitle) {
                        MobileProfilePINView(session: session, profile: kid, approvingTitle: item.identifier) {
                            deniedPresentationKey = nil
                            presentationRetry &+= 1
                        }
                    }
            }
            Button("Try Again") {
                deniedPresentationKey = nil
                presentationRetry &+= 1
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("mobile_detail_policy_retry")
        }
        .accessibilityIdentifier("mobile_detail_policy_restricted")
    }

    private var policyUnavailable: some View {
        ContentUnavailableView {
            Label("Couldn’t check content policy", systemImage: "wifi.exclamationmark")
        } description: {
            Text("Den couldn’t refresh this title right now. Check your connection and try again.")
        } actions: {
            Button("Try Again") {
                retryablePresentationKey = nil
                presentationRetry &+= 1
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("mobile_detail_policy_retry")
        }
        .accessibilityIdentifier("mobile_detail_policy_unavailable")
    }

    private var currentTitlePresentation: MobileDetailPresentation? {
        guard let titlePresentation, titlePresentation.item.identifier == item.identifier,
              titlePresentation.current(in: library) else { return nil }
        return titlePresentation
    }

    private var detailPresentationAuditValue: String {
        if !isCurrentContext { return "profile-changed" }
        if currentTitlePresentation != nil { return "visible" }
        if deniedPresentationKey == presentationAuthorityKey { return "restricted" }
        if retryablePresentationKey == presentationAuthorityKey { return "unavailable" }
        return "checking"
    }

    private func auditPresentationState() {
        MobilePresentationWorkAudit.record(
            .publish, surface: "detail:\(item.identifier)", value: detailPresentationAuditValue
        )
    }

    private var presentationRequestKey: String {
        "\(presentationAuthorityKey):\(presentationRetry):active=\(presentationActivity.allowsWork)"
    }

    private func reconcileTitlePresentation() async {
        let authorityKey = presentationAuthorityKey
        guard presentationActivity.allowsWork, isCurrentContext else { return }
        if currentTitlePresentation != nil { return }
        // Release every old-policy object before doing maturity/display I/O. The computed lease check already hid
        // it in the first render of the new revision; dropping the retained value also bounds memory while denied.
        titlePresentation = nil
        deniedPresentationKey = nil
        retryablePresentationKey = nil
        model.invalidate()
        playback.invalidate()
        downloads.invalidate()
        detailArtworkPrefetcher.stopPrefetching()
        let resolved = await state.resolveRetainedPresentation(item, library: library, context: context)
        guard !Task.isCancelled, presentationActivity.allowsWork, isCurrentContext,
              presentationAuthorityKey == authorityKey else { return }
        switch resolved {
        case .denied:
            deniedPresentationKey = authorityKey
        case .retryable:
            retryablePresentationKey = authorityKey
        case .authorized(let resolved):
            guard let presentation = MobileDetailPresentation(item: resolved, library: library),
                  presentation.current(in: library) else {
                retryablePresentationKey = authorityKey
                return
            }
            titlePresentation = presentation
        }
    }

    private var presentationIdentityKey: String {
        "\(ObjectIdentifier(library)):\(context.authority):\(item.identifier)"
    }

    private var presentationAuthorityKey: String {
        _ = library.presentationRevision // observe membership changes while retaining a per-title task key
        return "\(presentationIdentityKey):\(library.presentationAuthorityRevision(for: item.identifier))"
    }

    private func resetRetainedPresentation() {
        titlePresentation = nil
        deniedPresentationKey = nil
        retryablePresentationKey = nil
        model.invalidate()
        playback.invalidate()
        downloads.invalidate()
        detailArtworkPrefetcher.stopPrefetching()
    }

    @ViewBuilder private var currentDetail: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                backdrop
                titleBlock
                actions
                detailState
            }
            .frame(maxWidth: usesTwoColumnLayout ? 1_240 : .infinity)
            .frame(maxWidth: .infinity)
            .padding(.bottom, 36)
        }
        .refreshable { await refreshTitle() }
        .mobileScrollRestoration("vertical")
        .mobileScrollNamespace("detail:\(context.authority):\(item.identifier)")
        .ignoresSafeArea(edges: .top)
        .task(id: "\(detailLoadKey):active=\(detailPresentationActivity.allowsWork)") {
            guard detailPresentationActivity.allowsWork, isCurrentContext else {
                model.invalidate()
                return
            }
            // Opening a followed title takes it off Home's follows row.
            state.followUpdates.opened(item.identifier, state: state, library: library)
            await model.load(
                client: state.discoveryClient, identifier: item.identifier,
                allowsDiscovery: permitsNetwork, state: state, library: library,
                region: detailRegion,
                retentionAuthority: detailRetentionAuthority,
                allowsPublication: { allowsDetailPublication }
            )
        }
        .task(id: "\(detailWarmupKey):active=\(detailPresentationActivity.allowsWork)") {
            guard detailPresentationActivity.allowsWork,
                  let bundle = model.loadedBundle(
                    identifier: item.identifier, authority: detailRetentionAuthority
                  ),
                  permitsNetwork, isCurrentContext else { return }
            if bundle.detail.mediaType == .tv {
                let selection = await episodePresentation.configure(
                    state: state, library: library, detail: bundle.detail, context: context,
                    allowsDiscovery: permitsNetwork, heldSelection: selectedEpisode,
                    onTargetResolved: { coord in
                        guard detailPresentationActivity.allowsWork, isCurrentContext else { return }
                        if selectedEpisode == nil, let coord { selectedEpisode = coord }
                    }
                )
                guard !Task.isCancelled, detailPresentationActivity.allowsWork, isCurrentContext else { return }
                selectedEpisode = selection
            }
            // Give the first paint a beat before prefetching below-the-fold cast/recommendation artwork.
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard !Task.isCancelled, detailPresentationActivity.allowsWork, isCurrentContext else { return }
            prefetchDetailArtwork(bundle)
        }
        .task(id: cinemaAvailabilityKey) {
            await updateCinemaAvailability()
        }
        .task(id: "\(atlasConfigurationKey):airing:active=\(detailPresentationActivity.allowsWork)") {
            // A series' Ended/Returning, from den-atlas's schedule (TVmaze).
            airingStanding = nil
            guard detailPresentationActivity.allowsWork, item.identifier.mediaType == .tv,
                  permitsNetwork, isCurrentContext else { return }
            let standing = await state.airing(for: [AiringRef(tmdb: item.identifier.id)])[item.identifier.id]?
                .standing
            guard !Task.isCancelled, detailPresentationActivity.allowsWork, isCurrentContext else { return }
            airingStanding = standing
        }
        .task(id: "\(atlasConfigurationKey):atlas:\(atlasRetryRevision):active=\(detailPresentationActivity.allowsWork)") {
            if atlasSnapshot?.key != atlasConfigurationKey { atlasSnapshot = nil }
            guard detailPresentationActivity.allowsWork, permitsNetwork, isCurrentContext else { return }
            // Start optional rows once the primary title has had a frame to settle. Keeping this task on the
            // scroll view (rather than the lazy recommendation section) means Atlas is warm before scrolling.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            let key = atlasConfigurationKey
            guard !Task.isCancelled, detailPresentationActivity.allowsWork, isCurrentContext else { return }
            let mayStartAtlas = detailPresentationActivity.allowsWork && isCurrentContext
            guard let loaded = await MobileDetailShelfRetention.shared.shelves(key: key, load: {
                guard !Task.isCancelled, mayStartAtlas else { return nil }
                return await state.atlasDetail(item.identifier)
            }), !Task.isCancelled, detailPresentationActivity.allowsWork,
                  key == atlasConfigurationKey, isCurrentContext else { return }
            atlasSnapshot = MobileDetailAtlasSnapshot.accepting(
                loaded, requestedKey: key, currentKey: atlasConfigurationKey
            )
            prefetchAtlasArtwork(loaded.shelves)
        }
        .userActivity("fi.oxy.den.media", isActive: true) { activity in
            let handoffURL = DenContentLink.mediaURL(
                displayItem.identifier, title: displayItem.title
            )?.absoluteString ?? ""
            activity.title = displayItem.title
            // `webpageURL` accepts only HTTP(S); a custom scheme raises an Objective-C exception. Handoff keeps
            // Den's route in its private payload and stable target identifier instead.
            activity.userInfo = ["url": handoffURL]
            activity.requiredUserInfoKeys = ["url"]
            activity.targetContentIdentifier = "\(displayItem.mediaType.rawValue):\(displayItem.tmdbID.rawValue)"
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = true
        }
    }

    private var displayItem: MediaItem {
        if let bundle = model.loadedBundle(
            identifier: item.identifier, authority: detailRetentionAuthority
        ) { return bundle.detail.asItem }
        return currentTitlePresentation?.item ?? MediaItem(
            identifier: item.identifier, title: "", overview: "", posterPath: nil,
            backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
    }

    private var atlasConfigurationKey: String {
        // The installed addons themselves: Atlas rows depend on which hosts are installed, not on pinned keys.
        let addons = state.pairedLibrarySession?.installedAddons.map { "\($0.id)@\($0.host)" }.sorted()
            .joined(separator: ",") ?? "local"
        let policy = state.pairedLibrarySession?.playbackPreferences?.discoveryPolicyFragment ?? "default-policy"
        return "\(detailRetentionAuthority):\(policy):\(addons):\(item.identifier)"
    }

    private var detailLoadKey: String {
        "\(detailRetentionAuthority):\(item.identifier.mediaType.rawValue):\(item.identifier.id.rawValue)"
    }

    private var detailWarmupKey: String {
        guard let bundle = model.loadedBundle(
            identifier: item.identifier, authority: detailRetentionAuthority
        ) else { return detailLoadKey + ":pending" }
        return detailLoadKey + ":\(bundle.detail.hashValue)"
    }

    private var cinemaAvailabilityKey: String {
        let episode = selectedEpisode.map { "s\($0.season)e\($0.episode)" } ?? "title"
        return "\(detailRetentionAuthority):\(item.identifier):\(episode)"
            + ":active=\(detailPresentationActivity.allowsWork)"
    }

    private func updateCinemaAvailability() async {
        cinemaOnly = false
        guard detailPresentationActivity.allowsWork, isCurrentContext,
              item.identifier.mediaType != .person else { return }
        let expectedEpisode = item.identifier.mediaType == .tv ? selectedEpisode : nil
        guard item.identifier.mediaType != .tv || expectedEpisode != nil else { return }
        let availability = state.availability
        let authority = availability.captureAuthority()
        let verdict = await availability.availabilityState(item.identifier, episode: expectedEpisode)
        guard !Task.isCancelled, detailPresentationActivity.allowsWork, isCurrentContext,
              availability.isCurrent(authority),
              item.identifier.mediaType != .tv || selectedEpisode == expectedEpisode else { return }
        cinemaOnly = verdict.unavailabilityReason == .onlyCinemaRecordings
    }

    private func prefetchDetailArtwork(_ bundle: TMDBDetailBundle) {
        let cast = castEntries(bundle.credits).prefix(10).compactMap { images.profile($0.profilePath, .w185) }
        let recommendations = bundle.recommendations.items.prefix(10).compactMap {
            MobilePosterCard.posterURL($0, width: relatedCardWidth, displayScale: displayScale)
        }
        let fallback = images.backdrop(bundle.detail.backdropPath, .w780)
        let episodes = episodePresentation.episodes.prefix(10).compactMap {
            images.still($0.stillPath, .w500) ?? fallback
        }
        detailArtworkPrefetcher.startPrefetching(with: (cast + recommendations + episodes).uniqued())
    }

    private func prefetchAtlasArtwork(_ shelves: [DiscoveryShelf]) {
        let urls = shelves.prefix(MobileDetailAdmission.initialOptionalRows).flatMap { shelf in
            shelf.items.prefix(10).compactMap {
                MobilePosterCard.posterURL($0, width: relatedCardWidth, displayScale: displayScale)
            }
        }
        detailArtworkPrefetcher.startPrefetching(with: urls.uniqued())
    }

    private var detailClientIdentity: String { String(describing: ObjectIdentifier(state.discoveryClient)) }

    private var detailRetentionAuthority: String {
        let preferences = state.pairedLibrarySession?.playbackPreferences
        let warnings = preferences?.shownWarningCategories.sorted().joined(separator: ",") ?? "all-warnings"
        let ratings = (preferences?.enabledRatingSources ?? []).map(\.rawValue).sorted().joined(separator: ",")
        return "\(detailClientIdentity):\(context.authority):\(detailRegion):\(warnings):\(ratings):" +
            "\(state.pairedLibrarySession?.metadataAuthorityRevision ?? -1)"
    }

    private var detailRegion: String {
        MobileDetailAuthority.resolvedRegion(
            explicit: state.pairedLibrarySession?.playbackPreferences?.watchRegion
        )
    }

    private var detail: MediaDetail? {
        model.loadedBundle(identifier: item.identifier, authority: detailRetentionAuthority)?.detail
    }

    private var backdrop: some View {
        MobileDetailTrailer(
            state: state,
            item: displayItem,
            tmdbKey: trailerKey,
            artworkURL: images.backdrop(displayItem.backdropPath, .w1280)
                ?? images.poster(
                    displayItem.posterPath, DenImagePipeline.posterSize(displayWidth: nil, displayScale: displayScale)
                ),
            title: displayTitle
        )
        .frame(height: horizontalSizeClass == .regular ? 390 : 280)
    }

    private var trailerKey: String? {
        if case .loaded(let bundle) = model.phase { return bundle.trailerKey }
        return nil
    }

    private var titleBlock: some View {
        HStack(alignment: .top, spacing: MobileDetailHeaderLayout.gap(for: horizontalSizeClass)) {
            poster
            titleCopy
                .layoutPriority(1)
        }
        .padding(.horizontal, horizontalInset)
        .marginTopAfterBackdrop()
    }

    private var poster: some View {
        let size = MobileDetailHeaderLayout.posterSize(for: horizontalSizeClass)
        return MobileArtwork(
            url: images.poster(
                displayItem.posterPath,
                DenImagePipeline.posterSize(displayWidth: size.width, displayScale: displayScale)
            ),
            title: displayTitle, targetSize: nil
        )
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
            .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Poster")
            .accessibilityIdentifier("mobile_detail_poster")
            .accessibilityHidden(hidesPosterFromAccessibility)
    }

    private var titleCopy: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(displayTitle)
                .font(horizontalSizeClass == .regular ? .largeTitle.bold() : .title.bold())
            MobileDetailSupplementalMetadata(
                model: model, item: displayItem, detail: detail,
                enabledSources: enabledRatingSources,
                onSelectYear: { decade in
                    router?.showSearch(MobileSearchRoute(
                        query: "", scope: detailSearchScope, facetID: "decade-\(decade)"
                    ))
                },
                onSelectType: {
                    router?.showSearch(MobileSearchRoute(query: "", scope: detailSearchScope))
                },
                onShowWarnings: { showsContentWarnings = true },
                onRetryMaturity: retryDetailMaturity,
                airingStanding: airingStanding
            )
            if let genres = detail?.genres, !genres.isEmpty {
                MobileInlineLinks(
                    values: genres.map { MobileInlineLink(id: String($0.id), label: $0.name) },
                    accessibilityPrefix: "mobile_detail_genre"
                ) { genre in
                    router?.showSearch(MobileSearchRoute(
                        query: "", scope: detailSearchScope, facetID: "genre-\(genre.id)"
                    ))
                }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
    }

    private var detailSearchScope: TitleSearchScope {
        displayItem.identifier.mediaType == .movie ? .movies : .series
    }

    @ViewBuilder private var actions: some View {
        VStack(alignment: .leading, spacing: 10) {
            remoteControls
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    nativePlaybackAction(fullWidth: false)
                    Spacer(minLength: 8)
                    titleUtilityActions
                }
                VStack(alignment: .leading, spacing: 6) {
                    nativePlaybackAction(fullWidth: true)
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        titleUtilityActions
                    }
                }
            }
            playbackFeedback
            if cinemaOnly {
                Label("Only cinema recordings so far (camera or telesync) — poor picture and sound.",
                      systemImage: "film.stack")
                    .font(.footnote)
                    .foregroundStyle(MobileTheme.muted)
                    .accessibilityIdentifier("mobile_only_cinema_recordings")
            }
            nativePlaybackFeedback
            if displayItem.mediaType == .movie || !isSeasonDownloadPhase { downloadFeedback }
        }
        .padding(.horizontal, horizontalInset)
    }

    @ViewBuilder private var movieDownloadAction: some View {
        if displayItem.mediaType == .movie, let session = authorizedDownloadSession {
            Button {
                guard currentTitlePresentation != nil else { return }
                Task {
                    await downloads.begin(
                        item: displayItem, episode: selectedEpisode, state: state,
                        library: library, context: context
                    )
                }
            } label: {
                Image(systemName: "arrow.down.to.line")
                    .frame(width: utilityControlSize, height: utilityControlSize)
            }
            .buttonStyle(MobileQuietActionButtonStyle())
            .disabled(isMovieDownloadDisabled(session: session))
            .accessibilityLabel("Download")
            .accessibilityHint("Choose a release to download through your linked service")
            .accessibilityIdentifier("mobile_download")
        }
    }

    @ViewBuilder private var downloadFeedback: some View {
        switch downloads.phase {
        case .resolving:
            Label("Preparing download…", systemImage: "arrow.down.circle")
                .font(.footnote).foregroundStyle(MobileTheme.muted)
        case .queued:
            Label("Download started — it continues after you close Den.", systemImage: "checkmark.circle.fill")
                .font(.footnote.weight(.semibold)).foregroundStyle(MobileTheme.accent)
        case .preparingSeason(let checked, let total):
            Label("Preparing season: \(checked) of \(total)", systemImage: "arrow.down.circle")
                .font(.footnote).foregroundStyle(MobileTheme.muted)
        case .seasonQueued(let queued, let existing, let unavailable, let waiting):
            Label(
                "\(queued) queued · \(existing) already in Downloads"
                    + (unavailable > 0 ? " · \(unavailable) unavailable" : "")
                    + (waiting > 0 ? " · \(waiting) waiting for a release" : ""),
                systemImage: "checkmark.circle.fill"
            )
            .font(.footnote.weight(.semibold)).foregroundStyle(MobileTheme.accent)
        case .unavailable(let message), .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.footnote).foregroundStyle(MobileTheme.muted)
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder private func nativePlaybackAction(fullWidth: Bool) -> some View {
        let presentation = MobileDetailPlaybackPresentation.primaryAction(
            mediaType: displayItem.mediaType,
            selectedEpisode: selectedEpisode,
            isResolving: nativePlayback.phase == .resolving,
            isResuming: isResuming
        )
        if let active = activeRemotePlayback, let control = active.control,
           !control.isPlaying(), control.isControllable() {
            remoteResumeAction(playback: control, session: active.session, fullWidth: fullWidth)
        } else if let session = authorizedPlaybackSession, !session.playTargets.isEmpty {
            splitPlaybackAction(presentation: presentation, session: session, fullWidth: fullWidth)
        } else if playAvailability == .notAvailable {
            // Still a button where Play was: it opens the source list, which says each source's readiness.
            Button {
                showSourceBrowser()
            } label: {
                Label(MobileLocalization.string("Not available to play right now", locale: locale),
                      systemImage: "play.slash")
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: fullWidth ? .infinity : nil)
            }
            .buttonStyle(.denGlassProminent)
            .accessibilityIdentifier("mobile_play_here")
        } else {
            Button {
                beginPrimaryNativePlayback()
            } label: {
                Label(MobileLocalization.string(presentation.title, locale: locale), systemImage: "play.fill")
                    // Never wrap ("Pla-y"): a label too wide for the row makes ViewThatFits pick the stacked layout.
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: fullWidth ? .infinity : nil)
            }
            .buttonStyle(.denGlassProminent)
            .disabled(!presentation.isEnabled || !selectedEpisodeAllowsSourceActions)
            .accessibilityHint(MobileLocalization.string(presentation.accessibilityHint, locale: locale))
            .accessibilityIdentifier("mobile_play_here")
        }
    }

    private func remoteResumeAction(
        playback remote: PairedLibrarySession.RemotePlayback,
        session: PairedLibrarySession,
        fullWidth: Bool
    ) -> some View {
        HStack(spacing: 0) {
            Button {
                guard let presentation = currentTitlePresentation?.lease else { return }
                Task {
                    await playback.control(
                        .play, playback: remote,
                        expected: .init(item: displayItem, episode: remoteEpisode(remote)),
                        session: session,
                        context: .init(
                            state: state, library: library, authority: context,
                            presentation: presentation
                        )
                    )
                }
            } label: {
                Label("Resume on \(MobilePlaybackModel.name(for: remote.target))", systemImage: "play.fill")
                    .padding(.leading, 15).padding(.trailing, 12)
                    .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 46)
            }
            .buttonStyle(MobileSplitPlaybackSegmentStyle())
            .accessibilityIdentifier("mobile_resume_on_tv")

            Rectangle().fill(.white.opacity(0.18)).frame(width: 0.5, height: 24).accessibilityHidden(true)

            Menu {
                Button {
                    beginNativePlayback(automaticallyChoose: true, episode: remoteEpisode(remote))
                } label: {
                    Label("Resume here", systemImage: "iphone")
                }
                ForEach(session.playTargets.filter { $0.id != remote.target.id }) { target in
                    Button { send(to: target, using: session, episode: remoteEpisode(remote)) } label: {
                        Label(MobilePlaybackModel.name(for: target), systemImage: "tv")
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 48, height: 46).contentShape(Rectangle())
            }
            .buttonStyle(MobileSplitPlaybackSegmentStyle())
            .accessibilityLabel("Other ways to play")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(MobileTheme.foreground)
        .background { MobileSplitPlaybackBackground() }
        .clipShape(Capsule())
        .frame(maxWidth: fullWidth ? .infinity : nil)
        .disabled(playback.isBusy)
    }

    private func remoteEpisode(_ remote: PairedLibrarySession.RemotePlayback) -> EpisodeCoord? {
        MobileDetailPlaybackPresentation.remoteEpisode(season: remote.season, episode: remote.episode)
    }

    private func splitPlaybackAction(
        presentation: MobileDetailPlaybackPresentation.PrimaryAction,
        session: PairedLibrarySession,
        fullWidth: Bool
    ) -> some View {
        HStack(spacing: 0) {
            Button {
                beginPrimaryNativePlayback()
            } label: {
                Label(MobileLocalization.string(presentation.title, locale: locale), systemImage: "play.fill")
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    .padding(.leading, 15).padding(.trailing, 12)
                    .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 46)
            }
            .buttonStyle(MobileSplitPlaybackSegmentStyle())
            .accessibilityHint(MobileLocalization.string(presentation.accessibilityHint, locale: locale))
            .accessibilityIdentifier("mobile_play_here")

            Rectangle().fill(.white.opacity(0.18)).frame(width: 0.5, height: 24).accessibilityHidden(true)

            Menu {
                ForEach(session.playTargets) { target in
                    Button { send(to: target, using: session) } label: {
                        Label(MobilePlaybackModel.name(for: target), systemImage: "tv")
                    }
                }
            } label: {
                Image(systemName: "play.tv").frame(width: 48, height: 46).contentShape(Rectangle())
            }
            .buttonStyle(MobileSplitPlaybackSegmentStyle())
            .accessibilityLabel("Play on TV")
            .accessibilityHint("Choose a linked TV")
            .accessibilityIdentifier("mobile_play_on_tv")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(MobileTheme.foreground)
        .background { MobileSplitPlaybackBackground() }
        .clipShape(Capsule())
        .frame(maxWidth: fullWidth ? .infinity : nil)
        .disabled(!presentation.isEnabled || !selectedEpisodeAllowsSourceActions || playback.isBusy)
    }

    @ViewBuilder private var nativeSourcesAction: some View {
        Button {
            showSourceBrowser()
        } label: {
            Image(systemName: "list.bullet.rectangle")
                .frame(width: 44, height: 44)
        }
        .buttonStyle(MobileQuietActionButtonStyle())
        .disabled(nativePlayback.phase == .resolving)
        .accessibilityLabel("Sources")
        .accessibilityHint("Choose a release for the same title or episode as Play")
        .accessibilityIdentifier("mobile_detail_sources")
    }

    private func beginNativePlayback(
        automaticallyChoose: Bool, episode: EpisodeCoord? = nil, fresh: Bool = false,
        allowCinemaRecordings: Bool = false
    ) {
        Task {
            await resolveNativePlayback(automaticallyChoose: automaticallyChoose, episode: episode, fresh: fresh,
                                        allowCinemaRecordings: allowCinemaRecordings)
        }
    }

    private func beginPrimaryNativePlayback() {
        if cinemaOnly { nativePlayback.offerCinemaRecovery() } else { beginNativePlayback(automaticallyChoose: true) }
    }

    private func resolveNativePlayback(
        automaticallyChoose: Bool, episode: EpisodeCoord? = nil, fresh: Bool = false,
        allowCinemaRecordings: Bool = false
    ) async {
        let target = episode ?? selectedEpisode
        guard isCurrentContext, currentTitlePresentation != nil,
              allowsEpisodeSourceActions(target) else { return }
        await nativePlayback.begin(
            item: displayItem, episode: target,
            runtimeMinutes: MobileEpisodeSourceActionPolicy.runtimeMinutes(
                for: target, in: episodePresentation.episodes, fallback: detail?.runtime
            ),
            state: state, library: library, context: context,
            automaticallyChoose: automaticallyChoose, fresh: fresh,
            allowCinemaRecordings: allowCinemaRecordings,
            runtimeContext: MobileEpisodeRuntimeContext(
                episodes: episodePresentation.episodes, seriesFallback: detail?.runtime
            )
        )
        if let verdict = state.availability.cachedState(displayItem.identifier, episode: target) {
            cinemaOnly = verdict.unavailabilityReason == .onlyCinemaRecordings
        }
    }

    /// Pull-to-refresh: the title's metadata, the series' episodes and the release list are fetched again, each
    /// through the loader the page already uses, past the retained copies. The release lookup bypasses the HTTP
    /// cache (`fresh`), so the next Play or Sources reads the answer stored by this one, and it confirms the title's
    /// availability. It runs only once an episode (or a film) is selected, and never over a playing release.
    private func refreshTitle() async {
        guard detailPresentationActivity.allowsWork, isCurrentContext, permitsNetwork else { return }
        async let sources: Void = refreshSources()
        await model.load(
            client: state.discoveryClient, identifier: item.identifier,
            allowsDiscovery: permitsNetwork, state: state, library: library,
            region: detailRegion, retentionAuthority: detailRetentionAuthority, refreshing: true,
            allowsPublication: { allowsDetailPublication }
        )
        if let bundle = model.loadedBundle(identifier: item.identifier, authority: detailRetentionAuthority),
           bundle.detail.mediaType == .tv {
            let selection = await episodePresentation.configure(
                state: state, library: library, detail: bundle.detail, context: context,
                allowsDiscovery: permitsNetwork, heldSelection: selectedEpisode, reloading: true
            )
            if !Task.isCancelled, detailPresentationActivity.allowsWork, isCurrentContext {
                selectedEpisode = selection
            }
        }
        await sources
    }

    private func refreshSources() async {
        guard nativePlayback.player == nil, !showsSourceBrowser, nativePlayback.phase != .resolving,
              displayItem.mediaType != .tv || selectedEpisode != nil else { return }
        await resolveNativePlayback(automaticallyChoose: false, fresh: true)
    }

    private func showSourceBrowser() {
        guard isCurrentContext, currentTitlePresentation != nil else { return }
        showsSourceBrowser = true
        guard displayItem.mediaType != .tv || selectedEpisode != nil else { return }
        if !selectedEpisodeAllowsSourceActions {
            selectedEpisode = nil
            return
        }
        beginNativePlayback(automaticallyChoose: false)
    }

    private func selectEpisodeForSources(_ episode: EpisodeCoord) {
        guard MobileEpisodeSourceActionPolicy.allows(episode, in: episodePresentation.episodes) else { return }
        selectedEpisode = episode
        beginNativePlayback(automaticallyChoose: false)
    }

    private func retrySourceRefresh() {
        guard displayItem.mediaType != .tv || selectedEpisode != nil else { return }
        beginNativePlayback(automaticallyChoose: false, fresh: true)
    }

    /// What Play can promise for the title or selected episode, from the list last resolved for it; plain Play until
    /// one has been (the button never fetches sources for its own sake).
    private var playAvailability: SourceAvailability.PlayButton {
        guard let resolved = nativePlayback.playAvailability, resolved.item == displayItem.identifier,
              resolved.episode == selectedEpisode else { return .play }
        return resolved.button
    }

    @ViewBuilder private var nativePlaybackFeedback: some View {
        if playAvailability == .needsPreparing, nativePlayback.phase == .idle || nativePlayback.phase == .choosing {
            Group {
                if let tier = nativePlayback.playAvailability?.preparationTier {
                    Text(verbatim: tier.preparationNote(locale: locale))
                } else {
                    Text("Needs preparing — may take a while")
                }
            }
            .font(.footnote).foregroundStyle(MobileTheme.muted)
            .accessibilityIdentifier("mobile_detail_needs_preparing")
        }
        switch nativePlayback.phase {
        case .resolving:
            Label("Finding releases…", systemImage: "magnifyingglass")
                .font(.footnote).foregroundStyle(MobileTheme.muted)
        case .unavailable(let message), .failed(let message):
            Label {
                Text(verbatim: MobileLocalization.string(message, locale: locale))
            } icon: {
                Image(systemName: "play.slash")
            }
                .font(.footnote).foregroundStyle(MobileTheme.muted)
                .accessibilityIdentifier("mobile_native_playback_unavailable")
        case .idle, .choosing:
            EmptyView()
        }
    }

    @ViewBuilder private var playbackFeedback: some View {
        switch playback.phase {
        case .idle:
            if shouldExplainUnavailablePlayback {
                Label(unavailablePlaybackMessage, systemImage: "tv.slash")
                    .font(.footnote)
                    .foregroundStyle(MobileTheme.muted)
                    .accessibilityIdentifier("mobile_detail_playback_unavailable")
            }
        case .sending:
            Label("Sending to TV…", systemImage: "arrow.up.forward.app")
                .font(.footnote)
                .foregroundStyle(MobileTheme.muted)
        case .sent(let targetName):
            Label("Sent to \(targetName)", systemImage: "checkmark.circle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MobileTheme.accent)
        case .preparing(let targetName):
            Label("Preparing source on \(targetName)…", systemImage: "arrow.up.forward.app")
                .font(.footnote)
                .foregroundStyle(MobileTheme.muted)
        case .playing(let targetName):
            Label("Playing on \(targetName)", systemImage: "play.tv.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MobileTheme.accent)
        case .refused(let targetName, let reason):
            playResultProblem(playFailureMessage(reason, targetName: targetName), retry: reason.canRetry)
        case .unconfirmed(let targetName):
            playResultProblem("\(targetName) didn’t confirm it started.", retry: true)
        case .controlling:
            Label("Sending playback control…", systemImage: "arrow.up.forward.app")
                .font(.footnote)
                .foregroundStyle(MobileTheme.muted)
        case .controlled(let message):
            Label(message, systemImage: "checkmark.circle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MobileTheme.accent)
        case .failed:
            Label("Couldn’t reach the TV. Check that it’s online and try again.", systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(MobileTheme.danger)
        }
    }

    private func playFailureMessage(_ reason: PlayResultReason, targetName: String) -> LocalizedStringKey {
        switch reason {
        case .notAllowed: "\(targetName) didn’t play it: a content limit or profile there blocks it."
        case .noSource: "No playable source on \(targetName)."
        case .noTrailer: "No trailer to play on \(targetName)."
        case .superseded: "\(targetName) is playing something newer."
        case .expired: "\(targetName) got it too late to play it."
        case .failed: "Couldn’t start it on \(targetName)."
        }
    }

    /// What a TV reported against a request, with a fresh request as the way on when one could still succeed.
    @ViewBuilder private func playResultProblem(_ message: LocalizedStringKey, retry: Bool) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(MobileTheme.danger)
        if retry {
            Button("Try again") { Task { await playback.retry() } }
                .font(.footnote.weight(.semibold))
        }
    }

    @ViewBuilder private var remoteControls: some View {
        if let active = activeRemotePlayback {
            MobileRemotePlaybackWidget(
                state: state, session: active.session, library: library,
                playback: active.activity, controlPlayback: active.control
            )
        }
    }

    private func send(
        to target: LibraryDeviceDirectory.Device, using session: PairedLibrarySession,
        episode: EpisodeCoord? = nil
    ) {
        let targetEpisode = episode ?? selectedEpisode
        guard isCurrentContext, allowsEpisodeSourceActions(targetEpisode) else { return }
        guard let presentation = currentTitlePresentation?.lease else { return }
        Task {
            await playback.send(
                item: displayItem, episode: targetEpisode, target: target, session: session,
                context: .init(
                    state: state, library: library, authority: context, presentation: presentation
                )
            )
        }
    }

    private func playEpisode(_ coord: EpisodeCoord) {
        MobileEpisodeSourceActionPolicy.perform(
            coord, in: episodePresentation.episodes,
            whileCurrent: { isCurrentContext && currentTitlePresentation != nil }
        ) {
            selectedEpisode = coord
            Task {
                await nativePlayback.begin(
                    item: displayItem, episode: coord,
                    runtimeMinutes: MobileEpisodeSourceActionPolicy.runtimeMinutes(
                        for: coord, in: episodePresentation.episodes, fallback: detail?.runtime
                    ),
                    state: state, library: library, context: context, automaticallyChoose: true,
                    runtimeContext: MobileEpisodeRuntimeContext(
                        episodes: episodePresentation.episodes, seriesFallback: detail?.runtime
                    )
                )
            }
        }
    }

    private func showEpisodeSources(_ coord: EpisodeCoord) {
        showEpisodeSources(coord, fresh: false)
    }

    /// "Check for sources again": the same source browser, asked past the addon's caches, so what it shows is the
    /// outcome of looking again.
    private func recheckEpisodeSources(_ coord: EpisodeCoord) {
        showEpisodeSources(coord, fresh: true)
    }

    private func showEpisodeSources(_ coord: EpisodeCoord, fresh: Bool) {
        MobileEpisodeSourceActionPolicy.perform(
            coord, in: episodePresentation.episodes,
            whileCurrent: { isCurrentContext && currentTitlePresentation != nil }
        ) {
            selectedEpisode = coord
            showsSourceBrowser = true
            Task {
                await nativePlayback.begin(
                    item: displayItem, episode: coord,
                    runtimeMinutes: MobileEpisodeSourceActionPolicy.runtimeMinutes(
                        for: coord, in: episodePresentation.episodes, fallback: detail?.runtime
                    ),
                    state: state, library: library, context: context, fresh: fresh,
                    runtimeContext: MobileEpisodeRuntimeContext(
                        episodes: episodePresentation.episodes, seriesFallback: detail?.runtime
                    )
                )
            }
        }
    }

    private func playEpisodeOnTV(_ coord: EpisodeCoord, _ target: LibraryDeviceDirectory.Device) {
        MobileEpisodeSourceActionPolicy.perform(
            coord, in: episodePresentation.episodes,
            whileCurrent: { isCurrentContext && currentTitlePresentation != nil }
        ) {
            guard let presentation = currentTitlePresentation?.lease,
                  let session = authorizedPlaybackSession else { return }
            selectedEpisode = coord
            Task {
                await playback.send(
                    item: displayItem, episode: coord, target: target, session: session,
                    context: .init(
                        state: state, library: library, authority: context, presentation: presentation
                    )
                )
            }
        }
    }

    @ViewBuilder private var titleUtilityActions: some View {
        watchlistButton
        watchedButton
        followButton
        if let presentation = currentTitlePresentation?.lease {
            MobileReactionControl(
                state: state, library: library, item: displayItem, context: context,
                presentation: presentation, showsLabel: showsUtilityLabels
            )
        }
        if let shareURL {
            ShareLink(item: shareURL, subject: Text(displayTitle)) {
                Label("Share", systemImage: "square.and.arrow.up")
                    .labelStyle(MobileActionLabelStyle(showsTitle: showsUtilityLabels))
                    .frame(minWidth: utilityControlSize, minHeight: utilityControlSize)
            }
            .buttonStyle(MobileQuietActionButtonStyle(showsLabel: showsUtilityLabels))
            .accessibilityLabel("Share")
        }
        if displayItem.mediaType == .movie { nativeSourcesAction }
        movieDownloadAction
    }

    private var watchlistButton: some View {
        let listed = pendingWatchlist ?? library.isInWatchlist(item.identifier)
        return Button {
            setWatchlist(!listed)
        } label: {
            if isSavingWatchlist {
                ProgressView().controlSize(.small).accessibilityLabel("Loading").frame(width: utilityControlSize, height: utilityControlSize)
            } else {
                Label("Watchlist", systemImage: listed ? "bookmark.fill" : "bookmark")
                    .labelStyle(MobileActionLabelStyle(showsTitle: showsUtilityLabels))
                    .frame(minWidth: utilityControlSize, minHeight: utilityControlSize)
            }
        }
        .buttonStyle(MobileQuietActionButtonStyle(selected: listed, showsLabel: showsUtilityLabels))
        .disabled(isSavingWatchlist || mutationOutcome?.isSaving == true)
        .accessibilityLabel(listed ? "Remove from Watchlist" : "Add to Watchlist")
        .accessibilityIdentifier("mobile_detail_watchlist")
    }

    /// follows-v1: apart from the Watchlist; what it brings appears on Home's follows row. Absent without a profile
    /// library that has read to its head (a Visitor, or before the first sync).
    @ViewBuilder private var followButton: some View {
        if let session = state.pairedLibrarySession, let preferences = session.playbackPreferences {
            let key = Follows.key(displayItem.mediaType == .tv ? .tv : .movie, displayItem.tmdbID.rawValue)
            let following = preferences.follows[key] != nil
            Button {
                Task { await session.setFollow(key, !following, from: library) }
            } label: {
                Label("Follow", systemImage: following ? "bell.fill" : "bell")
                    .labelStyle(MobileActionLabelStyle(showsTitle: showsUtilityLabels))
                    .frame(minWidth: utilityControlSize, minHeight: utilityControlSize)
            }
            .buttonStyle(MobileQuietActionButtonStyle(selected: following, showsLabel: showsUtilityLabels))
            .accessibilityLabel(following ? "Unfollow" : "Follow")
            .accessibilityIdentifier("mobile_detail_follow")
        }
    }

    private var watchedButton: some View {
        let seen = pendingSeen ?? titleIsSeen
        return Button {
            if seen, displayItem.mediaType == .tv {
                confirmsSeriesReset = true
            } else {
                setTitleSeen(!seen)
            }
        } label: {
            if isSavingSeen {
                ProgressView().controlSize(.small).accessibilityLabel("Loading").frame(width: utilityControlSize, height: utilityControlSize)
            } else {
                Label("Seen", systemImage: seen ? "eye.fill" : "eye")
                    .labelStyle(MobileActionLabelStyle(showsTitle: showsUtilityLabels))
                    .frame(minWidth: utilityControlSize, minHeight: utilityControlSize)
            }
        }
        .buttonStyle(MobileQuietActionButtonStyle(selected: seen, showsLabel: showsUtilityLabels))
        .disabled(isSavingSeen || mutationOutcome?.isSaving == true
                  || (displayItem.mediaType == .tv && detail == nil))
        .accessibilityLabel(seen ? "Mark Unseen" : "Mark Seen")
        .accessibilityIdentifier("mobile_detail_watched")
    }

    private func setWatchlist(_ listed: Bool) {
        guard !isSavingWatchlist, mutationOutcome?.isSaving != true,
              let presentation = currentTitlePresentation else { return }
        let changingItem = displayItem
        let receipt = MobileTitleMutationOutcome.acquire(&mutationOutcome)
        receipt.perform(action: .watchlist, whileCurrent: {
            isCurrentContext && library.permitsPresentation(presentation.lease)
        }, operation: {
            pendingWatchlist = listed
            isSavingWatchlist = true
            defer {
                pendingWatchlist = nil
                isSavingWatchlist = false
            }
            return await library.setWatchlist(
                changingItem, listed: listed, whilePresenting: presentation.lease
            )
        })
    }

    private func setTitleSeen(_ seen: Bool) {
        guard !isSavingSeen, mutationOutcome?.isSaving != true,
              let presentation = currentTitlePresentation else { return }
        let changingItem = displayItem
        let receipt = MobileTitleMutationOutcome.acquire(&mutationOutcome)
        receipt.perform(action: .seen, whileCurrent: {
            isCurrentContext && library.permitsPresentation(presentation.lease)
        }, operation: {
            pendingSeen = seen
            isSavingSeen = true
            defer {
                pendingSeen = nil
                isSavingSeen = false
            }
            let changed: Bool
            if changingItem.mediaType == .tv, let detail {
                if seen {
                    changed = await episodePresentation.markSeries(
                        state: state, library: library, detail: detail, context: context,
                        presentation: presentation.lease
                    )
                } else {
                    changed = await episodePresentation.resetSeries(
                        state: state, library: library, detail: detail, context: context,
                        presentation: presentation.lease
                    )
                }
            } else {
                changed = await library.setWatched(
                    changingItem, watched: seen, whilePresenting: presentation.lease
                )
            }
            return changed
        })
    }

    private func setSeriesWatched(_ watched: Bool) { setTitleSeen(watched) }

    private func downloadSeason(_ season: Int) {
        guard currentTitlePresentation != nil else { return }
        let coordinates = episodePresentation.selections.map(\.coord)
        let watched = Set(episodePresentation.selections.filter(\.isWatched).map(\.coord))
        let episodes = episodePresentation.episodes
        Task {
            await downloads.beginSeason(
                item: displayItem, season: season, coordinates: coordinates, watched: watched,
                episodes: episodes, state: state, library: library, context: context, locale: locale
            )
        }
    }

    /// A season's progress is told beside its episodes (`MobileEpisodeSection`); an episode's own download is told here.
    private var isSeasonDownloadPhase: Bool {
        switch downloads.phase {
        case .preparingSeason, .seasonQueued: true
        default: false
        }
    }

    /// One episode's download, where this library can download at all.
    private var episodeDownload: ((EpisodeCoord) -> Void)? {
        guard authorizedDownloadSession != nil else { return nil }
        return { coord in
            MobileEpisodeSourceActionPolicy.perform(
                coord, in: episodePresentation.episodes,
                whileCurrent: { isCurrentContext && currentTitlePresentation != nil }
            ) {
                Task {
                    await downloads.begin(
                        item: displayItem, episode: coord, state: state, library: library, context: context
                    )
                }
            }
        }
    }

    static func blocksMovieDownload(_ download: HearthJobsClient.Download, for identifier: MediaIdentifier) -> Bool {
        download.content.mediaIdentifier == identifier
            && download.season == nil && download.episode == nil
            && download.state != .cancelled && download.state != .failed
    }

    private func isMovieDownloadDisabled(session: PairedLibrarySession) -> Bool {
        if downloads.phase == .resolving { return true }
        return session.jobDownloads.contains { Self.blocksMovieDownload($0, for: displayItem.identifier) }
    }

    private var downloadedEpisodes: Set<EpisodeCoord> {
        guard let session = authorizedDownloadSession else { return [] }
        return Set(session.jobDownloads.compactMap { entry in
            guard entry.content.mediaIdentifier == displayItem.identifier,
                  entry.state != .cancelled, entry.state != .failed,
                  let season = entry.season, let episode = entry.episode else { return nil }
            return EpisodeCoord(season: season, episode: episode)
        })
    }

    private var sourcePickerEpisodes: [EpisodeCoord] {
        guard displayItem.mediaType == .tv else { return [] }
        let blocked = MobileEpisodeSourceActionPolicy.blockedCoordinates(in: episodePresentation.episodes)
        return episodePresentation.selections.map(\.coord).filter { !blocked.contains($0) }
    }

    private var selectedEpisodeAllowsSourceActions: Bool {
        allowsEpisodeSourceActions(selectedEpisode)
    }

    private func allowsEpisodeSourceActions(_ episode: EpisodeCoord?) -> Bool {
        guard displayItem.mediaType == .tv else { return true }
        guard let episode else { return false }
        return MobileEpisodeSourceActionPolicy.allows(episode, in: episodePresentation.episodes)
    }

    private var titleIsSeen: Bool {
        if displayItem.mediaType == .tv { return episodePresentation.seriesState?.isComplete == true }
        return library.isWatched(item.identifier)
    }

    private var showsUtilityLabels: Bool {
        horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize
    }

    private var utilityControlSize: CGFloat { showsUtilityLabels ? 46 : 44 }

    private var isResuming: Bool {
        TitlePrimaryAction.resumes(
            mediaType: displayItem.mediaType, series: episodePresentation.seriesState,
            record: library.record(item.identifier)
        )
    }

    @ViewBuilder private var detailState: some View {
        switch model.presentationPhase(identifier: item.identifier, authority: detailRetentionAuthority) {
        case .idle, .loading:
            VStack(alignment: .leading, spacing: 12) {
                if !displayItem.overview.isEmpty { overview(displayItem.overview) }
                ProgressView("Loading details…")
                    .padding(.top, 8)
                    .padding(.horizontal, horizontalInset)
            }
        case .loaded(let bundle):
            if !bundle.detail.overview.isEmpty { overview(bundle.detail.overview) }
            MobileDetailAwards(model: model, horizontalInset: horizontalInset)
            MobileDetailMetadataSections(
                bundle: bundle, providerPhase: model.providerPhase, region: detailRegion,
                state: state, library: library, context: context, cardWidth: relatedCardWidth,
                retryProviders: retryDetailProviders
            )
            if bundle.detail.mediaType == .tv {
                MobileEpisodeSection(
                    state: state, library: library, detail: bundle.detail,
                    context: context, allowsDiscovery: permitsNetwork,
                    selectedEpisode: $selectedEpisode,
                    playTargets: authorizedPlaybackSession?.playTargets ?? [],
                    canDownloadSeason: authorizedDownloadSession != nil,
                    downloadPhase: downloads.phase,
                    onPlay: playEpisode,
                    onPlayOnTV: playEpisodeOnTV,
                    onSources: showEpisodeSources,
                    onRecheckSources: recheckEpisodeSources,
                    onBrowseSources: showSourceBrowser,
                    onDownloadSeason: downloadSeason,
                    onDownload: episodeDownload,
                    downloadedEpisodes: downloadedEpisodes,
                    model: episodePresentation
                )
            }
            let people = castEntries(bundle.credits)
            if !people.isEmpty { castRail(people) }
            MobileDetailAtlasRows(
                configurationKey: atlasConfigurationKey, snapshot: atlasSnapshot, item: displayItem,
                fallbackItems: visibleRelated(bundle.recommendations.items),
                state: state, library: library, allowsDiscovery: permitsNetwork,
                context: context, cardWidth: relatedCardWidth,
                retryFailures: { atlasRetryRevision &+= 1 }
            )
        case .restricted:
            statusCard(
                title: "More details unavailable for this profile",
                message: "Den is showing only metadata already synced into this profile’s library."
            )
            if displayItem.mediaType == .tv {
                MobileCachedEpisodeSection(
                    state: state, library: library, item: displayItem, context: context,
                    selectedEpisode: $selectedEpisode, onPlay: playEpisode
                )
            }
        case .failed:
            if !displayItem.overview.isEmpty { overview(displayItem.overview) }
            statusCard(
                title: "Couldn’t load more details",
                message: "The saved title and library actions are still available."
            ) {
                Task {
                    await model.load(
                        client: state.discoveryClient, identifier: item.identifier,
                        allowsDiscovery: permitsNetwork, state: state, library: library,
                        region: detailRegion,
                        retentionAuthority: detailRetentionAuthority,
                        allowsPublication: { allowsDetailPublication }
                    )
                }
            }
            if displayItem.mediaType == .tv {
                MobileCachedEpisodeSection(
                    state: state, library: library, item: displayItem, context: context,
                    selectedEpisode: $selectedEpisode, onPlay: playEpisode
                )
            }
        }
    }

    private func retryDetailMaturity() {
        Task {
            await model.retryMaturity(
                state: state, identifier: item.identifier, authority: detailRetentionAuthority,
                allowsPublication: { allowsDetailPublication }
            )
        }
    }

    private func retryDetailProviders() {
        model.retryProviders(
            client: state.discoveryClient, identifier: item.identifier, region: detailRegion,
            authority: detailRetentionAuthority,
            allowsPublication: { allowsDetailPublication }
        )
    }

    private func visibleRelated(_ raw: [MediaItem], ignoringYear: Bool = false) -> [MediaItem] {
        TitleRelatedRows.visible(PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, ignoringYearFloor: ignoringYear,
            isWatched: library.isWatched
        ), excluded: relatedRowsExcluded(state: state, library: library))
    }

    private func overview(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Overview").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Text(text)
                .font(.body)
                .foregroundStyle(MobileTheme.foreground.opacity(0.92))
                .lineSpacing(4)
        }
        .padding(.horizontal, horizontalInset)
        .frame(maxWidth: 760, alignment: .leading)
    }

    private struct CastEntry: Identifiable {
        let id: TMDBID
        let name: String
        let subtitle: String
        let profilePath: String?
    }

    private func castEntries(_ credits: Credits) -> [CastEntry] {
        var entries: [CastEntry] = []
        if let director = credits.director {
            entries.append(CastEntry(
                id: director.id, name: director.name, subtitle: "Director", profilePath: director.profilePath
            ))
        }
        entries += credits.topCast(12).map {
            CastEntry(id: $0.id, name: $0.name, subtitle: $0.character, profilePath: $0.profilePath)
        }
        return entries.uniqued(by: \.id)
    }

    private func castRail(_ cast: [CastEntry]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cast & Crew").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal) {
                MobileWindowedLazyHStack(cast, id: { $0.id }, alignment: .top, spacing: 14) { person in
                        NavigationLink {
                            MobilePersonView(
                                personID: person.id, state: state, library: library, context: context
                            )
                            .mobilePresentationRoute()
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                MobileArtwork(
                                    url: images.profile(person.profilePath, .w185), title: person.name
                                )
                                .frame(width: 104, height: 104)
                                .clipShape(Circle())
                                .accessibilityHidden(true)
                                Text(person.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                                Text(person.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            .frame(width: 104, alignment: .center)
                            .multilineTextAlignment(.center)
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(
                            person.subtitle.isEmpty ? person.name : "\(person.name), \(person.subtitle)"
                        )
                        .accessibilityHint("Opens this person’s filmography")
                } placeholder: { _ in
                    VStack(alignment: .leading, spacing: 7) {
                        Color.clear.frame(width: 104, height: 104)
                        Color.clear.frame(width: 104, height: 54)
                    }
                    .hidden()
                }
            }
            .mobileScrollRestoration("rail:cast", initialEdge: .leading)
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, horizontalInset)
    }

    private func statusCard(
        title: String,
        message: String,
        retry: (() -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: "info.circle")
                .font(.headline)
            Text(message).font(.subheadline).foregroundStyle(.secondary)
            if let retry { Button("Try Again", action: retry).buttonStyle(.bordered) }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
        .padding(.horizontal, horizontalInset)
    }

    private var displayTitle: String {
        displayItem.title.isEmpty
            ? "\(displayItem.mediaType.displayName) #\(displayItem.tmdbID.rawValue)"
            : displayItem.title
    }

    private var shareURL: URL? { MobileTitleShare.url(for: displayItem) }

    private var enabledRatingSources: Set<RatingSource> { state.enabledRatingSources }

    private var horizontalInset: CGFloat { horizontalSizeClass == .regular ? 28 : 16 }
    private var usesTwoColumnLayout: Bool {
        horizontalSizeClass == .regular && !dynamicTypeSize.isAccessibilitySize
    }
    private var relatedCardWidth: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return horizontalSizeClass == .regular ? 250 : 210 }
        return horizontalSizeClass == .regular ? 154 : 126
    }

    /// Re-evaluate the live profile even if SwiftUI briefly retains a destination while replacing its stack.
    /// `allowsDiscovery` can only narrow this gate; the live profile's policy decides what the queries may list.
    private var permitsNetwork: Bool {
        currentTitlePresentation != nil && isCurrentContext && allowsDiscovery && state.allowsDiscovery
    }

    private var allowsDetailPublication: Bool {
        detailPresentationActivity.allowsWork && isCurrentContext && currentTitlePresentation != nil
    }

    private var authorizedPlaybackSession: PairedLibrarySession? {
        guard currentTitlePresentation != nil else { return nil }
        return state.playbackSession(for: library, context: context)
    }

    private var authorizedDownloadSession: PairedLibrarySession? {
        guard currentTitlePresentation != nil, isCurrentContext, let session = state.pairedLibrarySession,
              state.library === library, session.library === library,
              session.status == .ready, session.activeProfile?.role != .visitor else { return nil }
        return session
    }

    private struct ActiveRemotePlayback {
        let session: PairedLibrarySession
        let activity: PairedLibrarySession.RemotePlayback
        let control: PairedLibrarySession.RemotePlayback?
    }

    private var activeRemotePlayback: ActiveRemotePlayback? {
        guard currentTitlePresentation != nil, isCurrentContext, let session = state.pairedLibrarySession,
              session.library === library, session.status == .ready,
              let activity = session.remoteActivity.first(where: {
                  $0.identifier == displayItem.identifier && $0.isControllable()
              }) else { return nil }
        let control = session.remotePlayback.flatMap { remote in
            remote.target.id == activity.target.id
                && remote.identifier == activity.identifier
                && remote.season == activity.season && remote.episode == activity.episode
                ? remote : nil
        }
        return ActiveRemotePlayback(session: session, activity: activity, control: control)
    }

    private var shouldExplainUnavailablePlayback: Bool {
        guard isCurrentContext, state.pairedLibrarySession != nil else { return false }
        return authorizedPlaybackSession == nil
    }

    private var unavailablePlaybackMessage: String {
        guard let session = state.pairedLibrarySession else { return "" }
        if session.status != .ready { return "Linked TVs are unavailable while the household reconnects." }
        return "No compatible linked TV is available."
    }

    private var sourcePickerPresented: Binding<Bool> {
        Binding(
            get: {
                guard currentTitlePresentation != nil, showsSourceBrowser,
                      nativePlayback.player == nil else { return false }
                switch nativePlayback.phase {
                case .unavailable, .failed: return false
                default: return true
                }
            },
            set: {
                showsSourceBrowser = $0
                if !$0 { nativePlayback.cancelChoosing() }
            }
        )
    }

    private var warningsPresented: Binding<Bool> {
        Binding(
            get: { currentTitlePresentation != nil && showsContentWarnings },
            set: { showsContentWarnings = $0 }
        )
    }

    private var seriesResetPresented: Binding<Bool> {
        Binding(
            get: { currentTitlePresentation != nil && confirmsSeriesReset },
            set: { confirmsSeriesReset = $0 }
        )
    }

    private var detailPresentationActivity: MobilePresentationActivity {
        MobileDetailPresentationCoverage.activity(
            base: presentationActivity, modalPresented: detailModalPresented
        )
    }

    private var detailModalPresented: Bool {
        sourcePickerPresented.wrappedValue
            || warningsPresented.wrappedValue || seriesResetPresented.wrappedValue
    }

    private var isCurrentContext: Bool {
        context.isCurrent(in: state, library: library)
    }

    private var hidesPosterFromAccessibility: Bool {
#if DEBUG
        ProcessInfo.processInfo.environment["DEN_MOBILE_UI_TESTING"] != "1"
#else
        true
#endif
    }
}

enum MobileDetailHeaderLayout {
    static func posterSize(for sizeClass: UserInterfaceSizeClass?) -> CGSize {
        let width: CGFloat = sizeClass == .regular ? 180 : 96
        return CGSize(width: width, height: width * 1.5)
    }

    static func gap(for sizeClass: UserInterfaceSizeClass?) -> CGFloat {
        sizeClass == .regular ? 40 : 20
    }
}

private struct MobileDetailAwards: View {
    let model: MobileDetailModel
    let horizontalInset: CGFloat

    @ViewBuilder var body: some View {
        if let awards = model.ratings?.awards, !awards.isEmpty {
            Label(awards, systemImage: "trophy")
                .font(.subheadline).foregroundStyle(.secondary)
                .padding(.horizontal, horizontalInset)
        }
    }
}

/// Ratings, maturity labels and warnings arrive after primary metadata. Reading their observable properties in
/// this child prevents those optional publications from rebuilding the trailer/header/episode subtree.
struct MobileDetailSupplementalMetadata: View {
    struct Rating: Identifiable, Equatable {
        let source: RatingSource
        let value: String
        let votes: String?
        let isPrimary: Bool
        var id: RatingSource { source }
    }

    let model: MobileDetailModel
    let item: MediaItem
    let detail: MediaDetail?
    let enabledSources: Set<RatingSource>
    let onSelectYear: (Int) -> Void
    let onSelectType: () -> Void
    let onShowWarnings: () -> Void
    let onRetryMaturity: () -> Void
    /// A series' standing from den-atlas's schedule, shown as "Ended" or "Returning".
    var airingStanding: SeriesAiring.Standing?
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !ratings.isEmpty { ratingsLine }
            factsLine
            if !model.maturityRatings.isEmpty {
                Text(MobileLocalization.maturityLine(model.maturityRatings, locale: locale))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel(AppLocalization.maturitySpoken(model.maturityRatings, locale: locale))
                    .accessibilityIdentifier("mobile_detail_maturity_ratings")
            }
            if model.maturityFailed {
                HStack(spacing: 8) {
                    Text("Official ratings couldn’t load.")
                        .font(.caption).foregroundStyle(.secondary)
                    if model.maturityBusy {
                        ProgressView().controlSize(.small).accessibilityLabel("Trying again…")
                    }
                    Button("Retry", action: onRetryMaturity)
                        .font(.caption.bold())
                        .disabled(model.maturityBusy)
                        .accessibilityIdentifier("mobile_detail_maturity_retry")
                }
            }
        }
    }

    private var ratings: [Rating] {
        MobileDetailMetadataPresentation.ratings(
            item: item, enrichment: model.ratings, enabledSources: enabledSources
        )
    }

    private var facts: [String] {
        MobileDetailMetadataPresentation.facts(item: item, detail: detail, locale: locale)
    }

    private var standingText: String? {
        switch airingStanding {
        case .ended: MobileLocalization.string("Ended", locale: locale)
        case .returning: MobileLocalization.string("Returning", locale: locale)
        case nil: nil
        }
    }

    private var ratingsLine: some View {
        MobileInlineFlowLayout(horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(ratings) { rating in
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if rating.isPrimary {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(Color.yellow)
                            .accessibilityHidden(true)
                    }
                    Text(rating.value)
                        .font(rating.isPrimary ? .title3.bold() : .subheadline.bold())
                        .monospacedDigit()
                    Text(rating.source.shortName)
                        .font(.caption)
                        .foregroundStyle(MobileTheme.muted)
                    if let votes = rating.votes {
                        Text("(\(votes))")
                            .font(.caption)
                            .foregroundStyle(MobileTheme.muted)
                    }
                }
            }
        }
        .accessibilityRepresentation {
            Text(ratings.map { "\($0.source.shortName) rating \($0.value)" }.joined(separator: ", "))
        }
    }

    private var factsLine: some View {
        MobileInlineFlowLayout(horizontalSpacing: 7, verticalSpacing: 4) {
            ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                Group {
                    if index == 0, let year = item.year {
                        Button { onSelectYear((year / 10) * 10) } label: { Text(fact) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("mobile_detail_year")
                    } else if index == facts.indices.last {
                        Button(action: onSelectType) { Text(fact) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("mobile_detail_type")
                    } else {
                        Text(fact)
                    }
                }
                if index != facts.indices.last {
                    Text("·").accessibilityHidden(true)
                }
            }
            if let certification = detail?.certification, !certification.isEmpty {
                Text(certification)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(MobileTheme.muted.opacity(0.7)))
            }
            if let standing = standingText {
                Text("·").accessibilityHidden(true)
                Text(standing)
                    .accessibilityIdentifier("mobile_detail_airing_status")
            }
            if !model.warnings.isEmpty {
                Button(action: onShowWarnings) {
                    Label("\(model.warnings.count)", systemImage: "exclamationmark.triangle")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(MobileTheme.muted.opacity(0.7)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Content warnings: \(model.warnings.count)")
                .accessibilityIdentifier("mobile_content_warnings_toggle")
            }
        }
        .font(.subheadline)
        .foregroundStyle(MobileTheme.muted)
    }
}

enum MobileDetailMetadataPresentation {
    static func ratings(
        item: MediaItem, enrichment: Ratings?, enabledSources: Set<RatingSource>
    ) -> [MobileDetailSupplementalMetadata.Rating] {
        let imdb = enabledSources.contains(.imdb) ? enrichment?.imdb : nil
        let tmdb = enabledSources.contains(.tmdb) && item.voteAverage > 0 ? item.voteAverage : nil
        var result: [MobileDetailSupplementalMetadata.Rating] = []
        if let imdb {
            result.append(.init(
                source: .imdb, value: String(format: "%.1f", imdb),
                votes: compact(enrichment?.imdbVotes), isPrimary: true
            ))
        } else if let tmdb {
            result.append(.init(
                source: .tmdb, value: String(format: "%.1f", tmdb),
                votes: compact(item.voteCount), isPrimary: true
            ))
        }
        if imdb != nil, let tmdb {
            result.append(.init(
                source: .tmdb, value: String(format: "%.1f", tmdb), votes: nil, isPrimary: false
            ))
        }
        if enabledSources.contains(.rottenTomatoes), let value = enrichment?.rottenTomatoes {
            result.append(.init(source: .rottenTomatoes, value: "\(value)%", votes: nil, isPrimary: false))
        }
        if enabledSources.contains(.metacritic), let value = enrichment?.metacritic {
            result.append(.init(source: .metacritic, value: "\(value)", votes: nil, isPrimary: false))
        }
        return result
    }

    static func facts(item: MediaItem, detail: MediaDetail?,
                      locale: Locale = Locale(identifier: "en")) -> [String] {
        let year = item.year.map(String.init)
        let runtime = detail?.runtime.map { "\($0) min" }
        let type = MobileLocalization.string(item.mediaType.displayName, locale: locale)
        return [year, runtime, type].compactMap { $0 }.filter { !$0.isEmpty }
    }

    private static func compact(_ value: Int?) -> String? {
        guard let value, value > 0 else { return nil }
        return value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }
}

enum MobileDetailShelfRoute: Equatable {
    case cursor
    case numberedStudio
    case inline

    static func resolve(_ shelfID: String) -> Self {
        if shelfID == "atlas-similar" || shelfID == "tmdb-more-like-this" { return .cursor }
        if shelfID.hasPrefix("atlas-studio:") { return .numberedStudio }
        return .inline
    }
}

/// Atlas owns an independent observation subtree so optional recommendation pages cannot invalidate the trailer,
/// primary metadata, action row, or episode list while their first frames are already interactive.
private struct MobileDetailAtlasRows: View {
    let configurationKey: String
    let snapshot: MobileDetailAtlasSnapshot?
    let item: MediaItem
    let fallbackItems: [MediaItem]
    let state: MobileAppState
    let library: LibraryModel
    let allowsDiscovery: Bool
    let context: MobileContentContext
    let cardWidth: CGFloat
    let retryFailures: () -> Void
    @State private var visibleLimit = MobileDetailAdmission.initialOptionalRows
    @State private var moreLikeThisShown = MobileDetailShownTitles()
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            ForEach(Array(shelves.prefix(visibleLimit))) { shelf in relatedRail(shelf) }
            if visibleLimit < shelves.count {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .onAppear {
                        visibleLimit = MobileDetailAdmission.next(
                            visibleLimit, total: shelves.count,
                            step: MobileDetailAdmission.optionalRowStep
                        )
                    }
                    .accessibilityLabel("Loading more recommendations")
            }
            if MobileDetailAtlasSnapshot.showsFallback(snapshot, currentKey: configurationKey,
                                                       atlasExpected: allowsDiscovery),
               !fallbackItems.isEmpty {
                relatedRail(DiscoveryShelf(
                    id: "tmdb-more-like-this", heading: .fixed("shelf.more_like_this", "More Like This"),
                    items: fallbackItems
                ))
            }
            if let failures = currentFailures, !failures.isEmpty {
                Button(action: retryFailures) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Some recommendations couldn’t load", systemImage: "wifi.exclamationmark")
                            .font(.headline)
                        Text(failureMessage(failures)).font(.callout).foregroundStyle(.secondary)
                        Text("Retry").font(.callout.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .padding(.horizontal, 16)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(MobileLocalization.string("Some recommendations couldn’t load", locale: locale)). "
                        + "\(failureMessage(failures)) \(MobileLocalization.string("Retry", locale: locale))."
                )
                .accessibilityIdentifier("mobile_detail_optional_retry")
            }
        }
        .onChange(of: configurationKey, initial: false) {
            visibleLimit = MobileDetailAdmission.initialOptionalRows
            moreLikeThisShown.ids = []
        }
    }

    private var rawShelves: [DiscoveryShelf] { snapshot?.shelves(for: configurationKey) ?? [] }

    private var currentFailures: [MobileDetailLaneFailure]? {
        guard snapshot?.key == configurationKey else { return nil }
        // More Like This owns its cursor, retained cards, and exact-page retry below. Rendering that failure here
        // duplicates the notice and leaves this full-fanout retry stale after the child pager recovers.
        return snapshot?.failures.filter { $0.id != "more-like-this" }
    }

    private func failureMessage(_ failures: [MobileDetailLaneFailure]) -> String {
        (failures.first?.cause ?? MobileDiscoveryFailure.unavailable.cause).message(locale: locale)
    }

    private var shelves: [DiscoveryShelf] {
        let excluded = relatedRowsExcluded(state: state, library: library)
        return rawShelves.compactMap { shelf in
            if shelf.id == "atlas-similar" {
                // Admission belongs to its cursor-owning pager. Preserve an empty shell when the first physical
                // page is locally hidden so the pager can advance to the next physical page instead of falling
                // back to TMDB and discarding Atlas identity.
                return !shelf.items.isEmpty || snapshot?.moreLikeThisCursor != nil ? shelf : nil
            }
            let ignoringYear = shelf.id == "atlas-franchise" || shelf.id == "tmdb-collection"
            let fresh = TitleRelatedRows.visible(visible(shelf.items, ignoringYear: ignoringYear), excluded: excluded)
                .filter { $0.identifier != item.identifier }.uniqued(by: \.identifier)
            return fresh.isEmpty ? nil : DiscoveryShelf(
                id: shelf.id, heading: shelf.heading, items: fresh, versionNotes: shelf.versionNotes
            )
        }
    }

    private func visible(_ raw: [MediaItem], ignoringYear: Bool) -> [MediaItem] {
        PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, ignoringYearFloor: ignoringYear,
            isWatched: library.isWatched
        )
    }

    @ViewBuilder private func relatedRail(_ shelf: DiscoveryShelf) -> some View {
        switch MobileDetailShelfRoute.resolve(shelf.id) {
        case .cursor:
            MobileDetailMoreLikeThisRail(
                shelf: shelf, detailID: item.identifier, blocked: blocked(for: shelf.id),
                shown: moreLikeThisShown,
                initialCursor: shelf.id == "atlas-similar"
                    ? snapshot?.moreLikeThisCursor : .recommendations(page: 2),
                configurationKey: configurationKey,
                initialFailure: snapshot?.failures.first(where: { $0.id == "more-like-this" })
                    .map { MobileDiscoveryFailure(cause: $0.cause) },
                state: state, library: library, allowsDiscovery: allowsDiscovery,
                context: context, cardWidth: cardWidth
            )
        case .numberedStudio, .inline:
            MobileDetailRelatedRail(
                shelf: shelf, detailID: item.identifier, blocked: blocked(for: shelf.id),
                alsoBlocked: shelf.id == "atlas-fan-picks" ? moreLikeThisShown : nil,
                state: state, library: library, allowsDiscovery: allowsDiscovery,
                context: context, cardWidth: cardWidth
            )
        }
    }

    private func blocked(for rowID: String) -> Set<MediaIdentifier> {
        let franchise = Set(rawShelves.filter {
            $0.id == "atlas-franchise" || $0.id == "tmdb-collection"
        }.flatMap(\.items).map(\.identifier))
        guard rowID == "atlas-fan-picks" else { return franchise }
        return TitleRelatedRows.fanPicksBlocked(
            title: item.identifier, franchise: franchise,
            versions: rawShelves.filter { $0.id == "atlas-versions" }.flatMap(\.items),
            moreLikeThisShown: Set(rawShelves.filter { $0.id == "atlas-similar" }.flatMap(\.items).map(\.identifier))
        )
    }
}

/// Every More Like This card handed to its rail, appended pages included, which You Might Also Like skips as the
/// Apple TV does (`TitleRelatedRows.fanPicksBlocked`). A reference, so the two rails share it without one page of
/// either re-rendering the other.
@MainActor
final class MobileDetailShownTitles {
    var ids: Set<MediaIdentifier> = []
}

private struct MobileDetailMoreLikeThisRail: View {
    let shelf: DiscoveryShelf
    let detailID: MediaIdentifier
    let blocked: Set<MediaIdentifier>
    let shown: MobileDetailShownTitles
    let initialCursor: MoreLikeThisPage.Cursor?
    let configurationKey: String
    let initialFailure: MobileDiscoveryFailure?
    let state: MobileAppState
    let library: LibraryModel
    let allowsDiscovery: Bool
    let context: MobileContentContext
    let cardWidth: CGFloat
    @State private var pager: MobileDetailMoreLikeThisCoordinator
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @Environment(\.locale) private var locale

    init(
        shelf: DiscoveryShelf, detailID: MediaIdentifier, blocked: Set<MediaIdentifier>,
        shown: MobileDetailShownTitles,
        initialCursor: MoreLikeThisPage.Cursor?, configurationKey: String,
        initialFailure: MobileDiscoveryFailure?,
        state: MobileAppState, library: LibraryModel, allowsDiscovery: Bool,
        context: MobileContentContext, cardWidth: CGFloat
    ) {
        self.shelf = shelf
        self.detailID = detailID
        self.blocked = blocked
        self.shown = shown
        self.initialCursor = initialCursor
        self.configurationKey = configurationKey
        self.initialFailure = initialFailure
        self.state = state
        self.library = library
        self.allowsDiscovery = allowsDiscovery
        self.context = context
        self.cardWidth = cardWidth
        _pager = State(initialValue: MobileDetailMoreLikeThisCoordinator(
            identity: Self.identity(configurationKey: configurationKey, detailID: detailID),
            items: shelf.items, cursor: initialCursor, failure: initialFailure,
            admit: { raw in
                Self.admitted(
                    raw, detailID: detailID, blocked: blocked, shown: shown, state: state, library: library,
                    context: context
                )
            }
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MobileMediaRail(
                title: shelf.heading, items: pager.items,
                state: state, library: library, allowsDiscovery: allowsDiscovery,
                context: context, cardWidth: cardWidth,
                loadMore: pager.loadMoreAvailable && !pager.retryAvailable ? { requestNextPage() } : nil
            )
            if let failure = pager.failure {
                Button { requestNextPage() } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Couldn’t load more", systemImage: "wifi.exclamationmark").font(.headline)
                        Text(verbatim: failure.localized(locale: locale)).font(.callout).foregroundStyle(.secondary)
                        Text(verbatim: MobileLocalization.string(
                            pager.isLoading ? "Trying again…" : "Retry", locale: locale
                        )).font(.callout.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(pager.isLoading)
                .padding(.horizontal, 16)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(MobileLocalization.string("Couldn’t load more", locale: locale)). "
                        + "\(failure.localized(locale: locale)) \(MobileLocalization.string("Retry", locale: locale))."
                )
                .accessibilityIdentifier("mobile_detail_more_like_this_retry")
            }
        }
        .task(id: "\(requestIdentity):active=\(presentationActivity.allowsWork)") {
            guard presentationActivity.allowsWork else {
                pager.invalidate()
                return
            }
            pager.replace(
                identity: requestIdentity, items: shelf.items, cursor: initialCursor, failure: initialFailure,
                admit: { admitted($0) }
            )
            if pager.items.isEmpty, !pager.finished, !pager.retryAvailable { await loadNextPage() }
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { pager.invalidate() }
        }
        .onDisappear { pager.invalidate() }
    }

    private var requestIdentity: String {
        let cards = shelf.items.map { String($0.hashValue) }.joined(separator: ",")
        return Self.identity(configurationKey: configurationKey, detailID: detailID)
            + ":\(String(describing: initialCursor)):failed=\(initialFailure.map { String(describing: $0.cause) } ?? "none"):cards=\(cards)"
    }

    private static func identity(configurationKey: String, detailID: MediaIdentifier) -> String {
        "\(configurationKey):\(detailID.mediaType.rawValue):\(detailID.id.rawValue)"
    }

    private func requestNextPage() {
        guard presentationActivity.allowsWork else { return }
        Task { await loadNextPage() }
    }

    private func loadNextPage() async {
        guard presentationActivity.allowsWork, !Task.isCancelled,
              context.isCurrent(in: state, library: library) else { return }
        await pager.next(load: { cursor, requestBudget in
            guard !Task.isCancelled, presentationActivity.allowsWork,
                  context.isCurrent(in: state, library: library) else { return .cancelled }
            return await state.atlasMoreLikeThisPage(
                detailID, cursor: cursor, requestBudget: requestBudget
            )
        }, admit: {
            guard presentationActivity.allowsWork, !Task.isCancelled else { return [] }
            return admitted($0)
        })
    }

    private func admitted(_ raw: [MediaItem]) -> [MediaItem] {
        Self.admitted(
            raw, detailID: detailID, blocked: blocked, shown: shown, state: state, library: library,
            context: context
        )
    }

    /// The franchise (`blocked`) has its own row above, and what this profile disliked (or watched, with Hide Watched
    /// on) is never recommended back — the rule the Apple TV's More Like This follows (`TitleRelatedRows.moreLikeThis`).
    private static func admitted( // swiftlint:disable:this function_parameter_count
        _ raw: [MediaItem], detailID: MediaIdentifier, blocked: Set<MediaIdentifier>,
        shown: MobileDetailShownTitles, state: MobileAppState, library: LibraryModel, context: MobileContentContext
    ) -> [MediaItem] {
        guard context.isCurrent(in: state, library: library) else { return [] }
        let filtered = PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, isWatched: library.isWatched
        )
        let admitted = TitleRelatedRows.moreLikeThis(
            filtered, title: detailID, franchise: blocked,
            excluded: relatedRowsExcluded(state: state, library: library)
        ).uniqued(by: \.identifier)
        shown.ids.formUnion(admitted.map(\.identifier))
        return admitted
    }
}

private enum MobileDetailRelatedPageStep {
    case data([MediaItem])
    case end
    case abort
}

private struct MobileDetailRelatedRail: View {
    let shelf: DiscoveryShelf
    let detailID: MediaIdentifier
    let blocked: Set<MediaIdentifier>
    /// Titles another rail is still adding (More Like This's appended pages), read when each page lands.
    let alsoBlocked: MobileDetailShownTitles?
    let state: MobileAppState
    let library: LibraryModel
    let allowsDiscovery: Bool
    let context: MobileContentContext
    let cardWidth: CGFloat
    @State private var items: [MediaItem]
    @State private var nextPage = 2
    @State private var isLoading = false
    @State private var reachedEnd = false
    @State private var pageFailure: MobileDiscoveryFailure?
    @State private var requestFence = MobileDetailPageFence()
    @State private var requestTask: Task<Void, Never>?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.mobilePresentationActivity) private var presentationActivity

    init(
        shelf: DiscoveryShelf, detailID: MediaIdentifier, blocked: Set<MediaIdentifier>,
        alsoBlocked: MobileDetailShownTitles? = nil,
        state: MobileAppState, library: LibraryModel, allowsDiscovery: Bool,
        context: MobileContentContext, cardWidth: CGFloat
    ) {
        self.shelf = shelf
        self.detailID = detailID
        self.blocked = blocked
        self.alsoBlocked = alsoBlocked
        self.state = state
        self.library = library
        self.allowsDiscovery = allowsDiscovery
        self.context = context
        self.cardWidth = cardWidth
        _items = State(initialValue: shelf.items)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if MobileDetailShelfRoute.resolve(shelf.id) == .numberedStudio {
                NavigationLink {
                    MobileDetailShelfPage(
                        shelf: shelf, detailID: detailID,
                        blocked: blocked.union(relatedRowsExcluded(state: state, library: library)),
                        state: state, library: library, context: context
                    )
                    .mobilePresentationRoute()
                } label: {
                    HStack {
                        Text(MobileLocalization.shelfTitle(shelf.heading, locale: locale))
                            .font(.title3.bold())
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
                }
                .buttonStyle(.plain)
            }
            MobileMediaRail(
                title: shelf.heading, items: items,
                state: state, library: library, allowsDiscovery: allowsDiscovery,
                context: context, cardWidth: cardWidth,
                loadMore: canLoadMore && pageFailure == nil ? { requestNextPage() } : nil,
                showsTitle: !shelf.id.hasPrefix("atlas-studio:"),
                captions: MobilePosterMetadata.versionCaptions(shelf, items: items, locale: locale)
            )
            if let pageFailure {
                Button { requestNextPage() } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Couldn’t load more", systemImage: "wifi.exclamationmark").font(.headline)
                        Text(verbatim: pageFailure.localized(locale: locale)).font(.callout).foregroundStyle(.secondary)
                        Text(verbatim: MobileLocalization.string(
                            isLoading ? "Trying again…" : "Retry", locale: locale
                        )).font(.callout.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .buttonStyle(.bordered)
                .disabled(isLoading)
                .padding(.horizontal, 16)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(MobileLocalization.string("Couldn’t load more", locale: locale)). "
                        + "\(pageFailure.localized(locale: locale)) \(MobileLocalization.string("Retry", locale: locale))."
                )
                .accessibilityIdentifier("mobile_detail_row_retry_\(shelf.id)")
            }
        }
        .onDisappear {
            cancelRequest()
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { cancelRequest() }
        }
    }

    private var canLoadMore: Bool {
        shelf.id == "atlas-fan-picks" || shelf.id.hasPrefix("atlas-studio:")
    }
    private func requestNextPage() {
        guard presentationActivity.allowsWork, !isLoading, !reachedEnd, canLoadMore else { return }
        isLoading = true
        let token = requestFence.begin()
        requestTask = Task {
            // A page can legitimately contain only items already used above. Continue until there is something
            // new to append so reaching the end of the currently visible rail never strands pagination.
            pageLoop: for _ in 0..<3 {
                guard presentationActivity.allowsWork, !Task.isCancelled,
                      context.isCurrent(in: state, library: library) else { return }
                let requestedPage = nextPage
                let outcome = await state.atlasDetailPage(detailID, rowID: shelf.id, page: requestedPage)
                let page: [MediaItem]
                switch accept(outcome, token: token) {
                case .abort:
                    return
                case .end:
                    break pageLoop
                case .data(let loaded):
                    page = loaded
                }
                nextPage = requestedPage + 1
                pageFailure = nil
                let existing = Set(items.map(\.identifier))
                let shownElsewhere = alsoBlocked?.ids ?? []
                let fresh = visible(page).filter {
                    $0.identifier != detailID && !blocked.contains($0.identifier)
                        && !shownElsewhere.contains($0.identifier) && !existing.contains($0.identifier)
                }.uniqued(by: \.identifier)
                if !fresh.isEmpty {
                    items.append(contentsOf: fresh)
                    break
                }
            }
            guard requestFence.accepts(
                token, contextIsCurrent: context.isCurrent(in: state, library: library),
                cancelled: Task.isCancelled
            ), presentationActivity.allowsWork else { return }
            isLoading = false
            requestTask = nil
        }
    }

    private func accept(_ outcome: MobileMediaPageOutcome, token: Int) -> MobileDetailRelatedPageStep {
        guard requestFence.accepts(
            token, contextIsCurrent: context.isCurrent(in: state, library: library),
            cancelled: Task.isCancelled
        ), presentationActivity.allowsWork else { return .abort }
        switch outcome {
        case .cancelled:
            return .abort
        case .failed(let failure):
            pageFailure = failure
            isLoading = false
            requestTask = nil
            return .abort
        case .empty:
            pageFailure = nil
            reachedEnd = true
            return .end
        case .data(let loaded):
            return .data(loaded)
        }
    }

    private func cancelRequest() {
        requestFence.invalidate()
        requestTask?.cancel()
        requestTask = nil
        isLoading = false
    }

    private func visible(_ raw: [MediaItem]) -> [MediaItem] {
        TitleRelatedRows.visible(PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, isWatched: library.isWatched
        ), excluded: relatedRowsExcluded(state: state, library: library))
    }
}

/// What no row under a title shows for the active profile (`TitleRelatedRows.excluded`): its disliked titles, and its
/// watched ones while Hide Watched is on — the same rule as Apple TV and Den Web.
@MainActor
private func relatedRowsExcluded(state: MobileAppState, library: LibraryModel) -> Set<MediaIdentifier> {
    TitleRelatedRows.excluded(
        records: library.presentedActiveRecords,
        hideWatched: state.pairedLibrarySession?.playbackPreferences?.hideWatched ?? false
    )
}

private struct MobileDetailShelfPage: View {
    let shelf: DiscoveryShelf
    let detailID: MediaIdentifier
    let blocked: Set<MediaIdentifier>
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var items: [MediaItem]
    @State private var page = 2
    @State private var loading = false
    @State private var reachedEnd = false
    @State private var pageFailure: MobileDiscoveryFailure?
    @State private var requestGeneration = 0
    @State private var loadTask: Task<Void, Never>?

    init(shelf: DiscoveryShelf, detailID: MediaIdentifier, blocked: Set<MediaIdentifier>,
         state: MobileAppState, library: LibraryModel, context: MobileContentContext) {
        precondition(MobileDetailShelfRoute.resolve(shelf.id) == .numberedStudio)
        self.shelf = shelf
        self.detailID = detailID
        self.blocked = blocked
        self.state = state
        self.library = library
        self.context = context
        _items = State(initialValue: shelf.items)
    }

    var body: some View {
        ScrollView {
            MobileWindowedLazyVGrid(
                items, id: { $0.identifier }, columns: MobilePosterGridLayout.columns(horizontalSizeClass),
                alignment: .leading, spacing: 24
            ) { item in
                    let index = items.firstIndex(where: { $0.identifier == item.identifier }) ?? 0
                    MobilePosterCard(
                        state: state, library: library, item: item,
                        allowsDiscovery: true, context: context, width: nil
                    )
                    .onAppear {
                        if index >= items.count - 6 { loadMore() }
                    }
            } placeholder: { _ in
                MobilePosterGridPlaceholder()
            }
            .padding(20)
            if let pageFailure {
                Button { loadMore(retrying: true) } label: {
                    VStack(spacing: 6) {
                        Label("Couldn’t load more", systemImage: "wifi.exclamationmark").font(.headline)
                        Text(verbatim: pageFailure.localized(locale: locale)).font(.callout).foregroundStyle(.secondary)
                        Text(verbatim: MobileLocalization.string(
                            loading ? "Trying again…" : "Retry", locale: locale
                        )).font(.callout.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(16)
                }
                .buttonStyle(.bordered)
                .disabled(loading)
                .padding(.horizontal, 20)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(MobileLocalization.string("Couldn’t load more", locale: locale)). "
                        + "\(pageFailure.localized(locale: locale)) \(MobileLocalization.string("Retry", locale: locale))."
                )
                .accessibilityIdentifier("mobile_detail_shelf_page_retry")
            }
        }
        .mobileScrollRestoration("vertical")
        .background(MobileTheme.background)
        .mobileScrollNamespace("detail-shelf:\(context.authority):\(detailID):\(shelf.id)")
        .navigationTitle(MobileLocalization.shelfTitle(shelf.heading, locale: locale))
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { cancelLoad() }
        }
        .onDisappear {
            cancelLoad()
        }
    }

    private func loadMore(retrying: Bool = false) {
        guard presentationActivity.allowsWork, !loading, !reachedEnd,
              retrying || pageFailure == nil else { return }
        loading = true
        let expected = requestGeneration
        let requestedPage = page
        loadTask = Task {
            guard presentationActivity.allowsWork, !Task.isCancelled,
                  context.isCurrent(in: state, library: library) else { return }
            let outcome = await state.atlasDetailPage(detailID, rowID: shelf.id, page: requestedPage)
            guard expected == requestGeneration, !Task.isCancelled,
                  presentationActivity.allowsWork,
                  context.isCurrent(in: state, library: library) else { return }
            let loaded: [MediaItem]
            switch outcome {
            case .cancelled:
                loading = false
                loadTask = nil
                return
            case .failed(let failure):
                pageFailure = failure
                loading = false
                loadTask = nil
                return
            case .empty:
                loaded = []
                reachedEnd = true
            case .data(let items):
                loaded = items
            }
            pageFailure = nil
            page = requestedPage + 1
            let existing = Set(items.map(\.identifier))
            items += loaded.filter {
                $0.identifier != detailID && !blocked.contains($0.identifier)
                    && !existing.contains($0.identifier)
            }.uniqued(by: \.identifier)
            loading = false
            loadTask = nil
        }
    }

    private func cancelLoad() {
        requestGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        loading = false
    }
}

private struct MobileContentWarningsSheet: View {
    let warnings: [ContentWarning]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(warnings) { warning in
                        Text(warning.displayName.localizedCapitalized)
                    }
                }
                Section {
                    Link("Powered by DoesTheDogDie.com", destination: URL(string: "https://www.doesthedogdie.com")!)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Content warnings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .accessibilityIdentifier("mobile_content_warnings")
        }
    }
}

private struct MobileSplitPlaybackSegmentStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? .white.opacity(0.08) : .clear)
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.42)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

private struct MobileSplitPlaybackBackground: View {
    var body: some View {
        if #available(iOS 26.0, *) {
            Color.clear.glassEffect(
                .regular.tint(.white.opacity(0.13)).interactive(),
                in: Capsule()
            )
        } else {
            Color.white.opacity(0.18)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
                .overlay { Capsule().stroke(.white.opacity(0.18), lineWidth: 0.75) }
        }
    }
}

private extension View {
    /// Pull the title block into the backdrop fade without making the flexible image size the scroll view.
    func marginTopAfterBackdrop() -> some View { padding(.top, -58) }
}
