import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

struct MobileNewEpisodeMonitorCadence: Equatable {
    private(set) var nextDue: Date?
    let interval: TimeInterval

    init(nextDue: Date? = nil, interval: TimeInterval = 300) {
        self.nextDue = nextDue
        self.interval = interval
    }

    func delay(until now: Date) -> TimeInterval? {
        nextDue.map { max(0, $0.timeIntervalSince(now)) }
    }

    mutating func didComplete(at now: Date) {
        nextDue = now.addingTimeInterval(interval)
    }
}
// Home keeps its billboard, owned rows, deep discovery feed, and shared rail presentation together.
// swiftlint:disable file_length

enum MobileHomeGeometry {
    static func horizontalInset(_ sizeClass: UserInterfaceSizeClass?) -> CGFloat {
        sizeClass == .regular ? 28 : 16
    }

    static func cardWidth(_ sizeClass: UserInterfaceSizeClass?, dynamicType: DynamicTypeSize) -> CGFloat {
        if dynamicType.isAccessibilitySize { return sizeClass == .regular ? 260 : 220 }
        return sizeClass == .regular ? 164 : 132
    }

    static func billboardHeight(_ sizeClass: UserInterfaceSizeClass?, dynamicType: DynamicTypeSize) -> CGFloat {
        if dynamicType.isAccessibilitySize { return sizeClass == .regular ? 760 : 680 }
        return sizeClass == .regular ? 520 : 430
    }

}

enum MobileHomeContinueSlot: Equatable {
    case loading
    case records(SavedContinueWatching)
    case absent

    static func resolve(
        hasEpisodeStore: Bool, fresh: SavedContinueWatching?, kept: SavedContinueWatching?,
        titleRecords: [LibraryRecord]
    ) -> Self {
        if let fresh { return fresh.records.isEmpty ? .absent : .records(fresh) }
        if let kept { return kept.records.isEmpty ? .absent : .records(kept) }
        if hasEpisodeStore { return .loading }
        guard !titleRecords.isEmpty else { return .absent }
        return .records(SavedContinueWatching(records: titleRecords, subtitles: [:]))
    }
}

enum MobileHomeContinueAuthorization {
    static func filtered(
        _ value: SavedContinueWatching, permits: (MediaIdentifier) -> Bool
    ) -> SavedContinueWatching {
        let records = value.records.filter { permits($0.id) }
        let identifiers = Set(records.map(\.id))
        return SavedContinueWatching(
            records: records, subtitles: value.subtitles.filter { identifiers.contains($0.key) }
        )
    }
}

/// What Home's Continue Watching rail is drawn from. Each part is a value its owner replaces only when it changes,
/// so comparing an unchanged source is a few storage identity checks.
struct MobileContinueRailSource: Equatable {
    let hasEpisodeStore: Bool
    let collections: EpisodeLibraryCollections?
    let kept: SavedContinueWatching?
    let titleRecords: [LibraryRecord]
    let newEpisodes: [NewEpisode]
    let locale: Locale
    /// O(1) authority stamp that makes the cached `Derived` rail re-run its render-boundary permit filter.
    let presentationRevision: Int
}

enum MobileContinueRail: Equatable {
    case loading
    case cells([MobileRailCell])
    case absent
}

/// What a saved-titles rail is drawn from: its records and the series sizes.
struct MobileSavedRailSource: Equatable {
    let records: [LibraryRecord]
    let sizes: [MediaIdentifier: PosterSeriesSize]
}

enum MobileHomeDiscoveryComposition {
    nonisolated static func stableRows(
        core: [DiscoveryShelf], atlas: [DiscoveryShelf], coreSettled: Bool
    ) -> [DiscoveryShelf] {
        core + (coreSettled ? atlas : [])
    }

    nonisolated static func admitted(limit: Int, curated: Int, deep: Int) -> (curated: Int, deep: Int) {
        let curatedCount = min(max(0, limit), curated)
        return (curatedCount, min(max(0, limit - curatedCount), deep))
    }

    /// Keep several independent deep rows loading ahead of the viewer. Waiting for every row in the current pair
    /// made one slow or heavily filtered category serialize the complete tail; web instead lets each admitted row
    /// load independently while its idle scheduler continues mounting rows ahead. Four covers more than a phone
    /// viewport of rails while leaving CPU and connection capacity for their poster requests.
    nonisolated static func deepPrefetchTarget(
        admittedDeepCount: Int, deepCategories: [DiscoveryCategory], settled: Set<String>,
        maximumInFlight: Int = 4
    ) -> Int {
        let admitted = deepCategories.prefix(max(0, admittedDeepCount))
        let inFlight = admitted.reduce(into: 0) { count, category in
            if !settled.contains(category.id) { count += 1 }
        }
        let capacity = max(0, maximumInFlight - inFlight)
        return min(deepCategories.count, max(0, admittedDeepCount) + capacity)
    }

    /// Web starts the next two rows within three viewports of Home's tail. SwiftUI's LazyVStack look-ahead is
    /// substantially shorter, so relying on child `onAppear` makes a quick phone scroll outrun row I/O.
    nonisolated static func isNearTail(
        contentHeight: CGFloat, offset: CGFloat, viewportHeight: CGFloat, screens: CGFloat = 3
    ) -> Bool {
        guard viewportHeight > 0 else { return false }
        return contentHeight - offset - viewportHeight <= viewportHeight * screens
    }
}

enum MobileHomeCategoryFill {
    static let targetCount = 8
    static let maximumBurst = 3

    nonisolated static func needsAnotherPage(
        addedCount: Int, attempts: Int, reachedEnd: Bool
    ) -> Bool {
        !reachedEnd && attempts < maximumBurst && addedCount < targetCount
    }
}

struct MobilePresentationTaskKey<Value: Hashable>: Hashable {
    let value: Value
    let active: Bool
}

/// Coalesces a burst of main-actor callbacks without putting the bookkeeping task itself in SwiftUI observation.
/// Storing a `Task` in `@State` would invalidate the view once when scheduled and again when cleared—the exact
/// graph churn this helper exists to prevent.
@MainActor
final class MobileDeferredAction {
    private var task: Task<Void, Never>?

    func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) {
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            task = nil
            action()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// Owns the explicit service-directory Retry independently of SwiftUI's automatic `.task` lifetime. The view
/// cancels it on disappearance or authority replacement; the model's generation fence handles loaders that
/// still complete after cancellation.
@MainActor
private final class MobileHomeServiceRetry {
    private var task: Task<Void, Never>?
    private var owner: UUID?

    func start(_ action: @escaping @MainActor () async -> Void) {
        guard task == nil else { return }
        let requestedOwner = UUID()
        owner = requestedOwner
        task = Task { @MainActor [weak self] in
            await action()
            guard let self, self.owner == requestedOwner else { return }
            self.owner = nil
            self.task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        owner = nil
    }
}

private struct MobileHomeDiscoveryViewport: Equatable {
    let contentHeight: CGFloat
    let offset: CGFloat
    let viewportHeight: CGFloat

    var isNearTail: Bool {
        MobileHomeDiscoveryComposition.isNearTail(
            contentHeight: contentHeight, offset: offset, viewportHeight: viewportHeight
        )
    }
}

/// Compact scroll-geometry projection for `onScrollGeometryChange`: stays constant during 120Hz scrolling away
/// from the tail, and changes only on `isNearTail` flips or when mounted rows grow `contentHeight` while near
/// the tail so progressive discovery admission never stalls.
private struct MobileHomeTailTrigger: Equatable {
    let isNearTail: Bool
    let nearTailHeightBucket: Int
}

// Home owns the stable row ordering and caches that prevent async discovery lanes from reshuffling the page.
// swiftlint:disable:next type_body_length
struct MobileHomeView: View {
    let state: MobileAppState
    let library: LibraryModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    /// Names this Home in render counts; see `RenderCount.homesOnScreen`.
    @State private var renderOwner = String(UUID().uuidString.prefix(4))
    @State private var model = MobileHomeModel()
    private var episodeCollections: MobileEpisodeCollectionsModel { state.episodeCollections(for: library) }
    @State private var atlas = MobileAtlasContent()
    @State private var services = MobileHomeServicesModel()
    @State private var serviceRetry = MobileHomeServiceRetry()
    @State private var keptContinue: SavedContinueWatching?
    @State private var visibleDiscoveryRowCount = 2
    @State private var loadedDiscoveryScope: String?
    @State private var atlasHydrationOwner: UUID?
    @State private var atlasHydrationScope: String?
    @State private var aheadPosterAdmissionOwner = UUID()
    @State private var deepCategories: [DiscoveryCategory] = []
    @State private var settledDeepCategoryIDs: Set<String> = []
    @State private var settledDeepCategoryScope: String?
    @State private var isNearDiscoveryTail = false
    @State private var atlasPresentationRevision = 0
    /// One immutable UI publication for independently finishing core/Atlas/cache lanes. Publishing its hero and
    /// rows as separate state writes dirtied the full Home graph twice for every reconciliation burst.
    @State private var discoveryPresentation = DiscoveryPresentation(curated: [], hero: [])
    @State private var deferredDiscoveryAdmission = MobileDeferredAction()
    @State private var presentationRefreshGate = MobilePresentationRefreshGate()
    @State private var requestGate = MobilePresentationRequestGate()
    @State private var newEpisodeCadence = MobileNewEpisodeMonitorCadence()
    /// The owned rails' cells, worked out again only when what they show changed.
    @State private var continueRail = Derived<MobileContinueRailSource, MobileContinueRail>()
    @State private var watchlistRail = Derived<MobileSavedRailSource, [MobileRailCell]>()

    private var allowsDiscovery: Bool { state.allowsDiscovery }

    private var context: MobileContentContext {
        MobileContentContext(state: state, library: library)
    }

    private var cardWidth: CGFloat {
        MobileHomeGeometry.cardWidth(horizontalSizeClass, dynamicType: dynamicTypeSize)
    }
    private var horizontalInset: CGFloat { MobileHomeGeometry.horizontalInset(horizontalSizeClass) }
    private var homeHydrationScope: String {
        "home:\(context.authority):\(discoveryPolicyKey)"
    }
    private var followsConfigurationKey: String {
        let follows = state.pairedLibrarySession?.library === library
            ? state.pairedLibrarySession?.playbackPreferences?.follows ?? [:] : [:]
        return "\(context.authority):" + follows.keys.sorted().joined(separator: ",")
    }
    private var addonReadConfigurationKey: String {
        let status = state.pairedLibrarySession?.library === library
            ? String(describing: state.pairedLibrarySession?.status) : "local"
        return "\(context.authority):\(status):\(state.playbackSourceAuthority(for: context))"
    }
    private var remoteActivity: [PairedLibrarySession.RemotePlayback] {
        guard context.isCurrent(in: state, library: library),
              let session = state.pairedLibrarySession, session.library === library else { return [] }
        return session.remoteActivity
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                hero
                remotePlaybackWidget
                ownedRails
                discoveryContent
                MobileHomeAddonCatalogShelves(
                    state: state, library: library, context: context, horizontalInset: horizontalInset
                )
            }
            .padding(.bottom, 36)
        }
        .mobileScrollRestoration("vertical")
        .ignoresSafeArea(edges: .top)
        .background(MobileTheme.background)
        .mobileScrollNamespace("home:\(context.authority)")
        .accessibilityIdentifier("mobile_home")
        .onScrollGeometryChange(for: MobileHomeTailTrigger.self) { geometry in
            let nearTail = MobileHomeDiscoveryViewport(
                contentHeight: geometry.contentSize.height, offset: geometry.contentOffset.y,
                viewportHeight: geometry.containerSize.height
            ).isNearTail
            return MobileHomeTailTrigger(
                isNearTail: nearTail,
                nearTailHeightBucket: nearTail ? Int(geometry.contentSize.height / 120) : 0
            )
        } action: { _, trigger in
            if isNearDiscoveryTail != trigger.isNearTail { isNearDiscoveryTail = trigger.isNearTail }
            if trigger.isNearTail { admitMoreDiscoveryRowsIfReady() }
        }
        .refreshable {
            if !state.isContinuingLocally, let session = state.pairedLibrarySession, session.library === library {
                await session.synchronize()
            } else {
                await library.refresh()
            }
            await refreshContinueWatching(loadSaved: false)
            async let discovery: Void = loadDiscovery()
            async let atlasLoad: Void = loadAtlas(hydrationScope: homeHydrationScope)
            async let addonLoad: Void = state.addonRead.refresh(
                state: state, library: library, http: state.addonReadHTTP
            )
            _ = await (discovery, atlasLoad, addonLoad)
        }
        .task(id: MobilePresentationTaskKey(
            value: discoveryConfigurationKey, active: presentationActivity.allowsWork
        )) {
            let key = discoveryConfigurationKey
            guard requestGate.admit(lane: "home-load", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "home-load", key: key) } }
            if loadedDiscoveryScope != homeHydrationScope {
                loadedDiscoveryScope = homeHydrationScope
                visibleDiscoveryRowCount = 2
            }
            if settledDeepCategoryScope != homeHydrationScope {
                settledDeepCategoryScope = homeHydrationScope
                settledDeepCategoryIDs.removeAll()
            }
            await loadDiscovery()
            guard !Task.isCancelled, presentationActivity.allowsWork, key == discoveryConfigurationKey else { return }
            requestGate.complete(lane: "home-load", key: key)
            completed = true
        }
        .task(id: MobilePresentationTaskKey(
            value: atlasConfigurationKey, active: presentationActivity.allowsWork
        )) {
            let key = atlasConfigurationKey
            guard requestGate.admit(lane: "home-atlas", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "home-atlas", key: key) } }
            let scope = homeHydrationScope
            let owner = UUID()
            atlasHydrationScope = scope
            atlasHydrationOwner = owner
            await state.claimHomeAtlasHydration(scope: scope, owner: owner)
            guard !Task.isCancelled, atlasHydrationOwner == owner else { return }
            await loadAtlas(hydrationScope: scope)
            guard !Task.isCancelled, presentationActivity.allowsWork, key == atlasConfigurationKey else { return }
            requestGate.complete(lane: "home-atlas", key: key)
            completed = true
        }
        .task(id: MobilePresentationTaskKey(
            value: continueConfigurationKey, active: presentationActivity.allowsWork
        )) {
            let key = continueConfigurationKey
            guard requestGate.admit(lane: "home-continue", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "home-continue", key: key) } }
            await refreshContinueWatching()
            guard !Task.isCancelled, presentationActivity.allowsWork, key == continueConfigurationKey else { return }
            requestGate.complete(lane: "home-continue", key: key)
            completed = true
        }
        // The follows row is reconciled when Home comes into view or to the foreground and when the follows change;
        // never on a timer.
        .task(id: MobilePresentationTaskKey(
            value: followsConfigurationKey, active: presentationActivity.allowsWork
        )) {
            guard presentationActivity.allowsWork else { return }
            await state.followUpdates.reconcile(state, library: library)
        }
        .task(id: MobilePresentationTaskKey(
            value: addonReadConfigurationKey, active: presentationActivity.allowsWork
        )) {
            let key = addonReadConfigurationKey
            guard requestGate.admit(lane: "home-addon-read", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "home-addon-read", key: key) } }
            await state.addonRead.refresh(state: state, library: library, http: state.addonReadHTTP)
            guard !Task.isCancelled, presentationActivity.allowsWork,
                  key == addonReadConfigurationKey else { return }
            requestGate.complete(lane: "home-addon-read", key: key)
            completed = true
        }
        // New episodes of followed series while Home is in front: a pass every five minutes (each episode's fresh
        // source search is held to once per 30 minutes by the shared monitor), and the background refresh asked for.
        // Keyed without `airingRevision` so committing airing dates never cancels the in-flight pass mid-way.
        .task(id: MobilePresentationTaskKey(
            value: newEpisodeConfigurationKey, active: presentationActivity.allowsWork
        )) {
            guard presentationActivity.allowsWork, allowsDiscovery else { return }
            while !Task.isCancelled {
                if let delay = newEpisodeCadence.delay(until: Date()), delay > 0 {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, presentationActivity.allowsWork else { return }
                }
                await state.checkNewEpisodes(library: library, context: context)
                guard !Task.isCancelled, presentationActivity.allowsWork else { return }
                MobileNewEpisodeNotifications.scheduleRefresh()
                let candidates = state.followUpdates.notificationCandidates(state, library: library)
                let usefulFollowUpdates = state.pairedLibrarySession.flatMap {
                    MobileFollowUpdateNotifications.profileKey($0)
                }.map {
                    MobileFollowUpdateNotifications.hasUsefulCandidates(candidates, profile: $0)
                } ?? false
                await MobileNewEpisodeNotifications.requestPermissionIfUseful(
                    state.followedAiring, hasFollowUpdates: usefulFollowUpdates
                )
                guard !Task.isCancelled, presentationActivity.allowsWork else { return }
                newEpisodeCadence.didComplete(at: Date())
            }
        }
        .task(id: MobilePresentationTaskKey(
            value: serviceConfigurationKey, active: presentationActivity.allowsWork
        )) {
            let key = serviceConfigurationKey
            serviceRetry.cancel()
            guard requestGate.admit(lane: "home-services", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "home-services", key: key) } }
            await services.load(
                client: state.discoveryClient,
                preferences: state.pairedLibrarySession?.playbackPreferences,
                authority: key
            )
            guard !Task.isCancelled, presentationActivity.allowsWork, key == serviceConfigurationKey else { return }
            requestGate.complete(lane: "home-services", key: key)
            completed = true
        }
        .task(id: MobilePresentationTaskKey(
            value: deepCategoriesKey, active: presentationActivity.allowsWork
        )) {
            let key = deepCategoriesKey
            guard requestGate.admit(lane: "home-deep", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "home-deep", key: key) } }
            await refreshDeepCategories()
            guard !Task.isCancelled, presentationActivity.allowsWork, key == deepCategoriesKey else { return }
            requestGate.complete(lane: "home-deep", key: key)
            completed = true
        }
        .task(id: MobilePresentationTaskKey(
            value: discoveryPresentationKey, active: presentationActivity.allowsWork
        )) {
            let key = discoveryPresentationKey
            guard presentationRefreshGate.admit(
                lane: "home-discovery", key: key, activity: presentationActivity
            ) else { return }
            var didComplete = false
            defer {
                if !didComplete { presentationRefreshGate.abandon(lane: "home-discovery", key: key) }
            }
            guard await refreshDiscoveryPresentation(key: key), presentationActivity.allowsWork,
                  key == discoveryPresentationKey else { return }
            presentationRefreshGate.complete(lane: "home-discovery", key: key)
            didComplete = true
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            guard !active else { return }
            presentationRefreshGate.suspend(lane: "home-discovery", key: discoveryPresentationKey)
            suspendHomeRequests()
            deferredDiscoveryAdmission.cancel()
            model.invalidate()
            MobileHomePosterAdmission.stop()
            if let scope = atlasHydrationScope, let owner = atlasHydrationOwner {
                Task { await state.invalidateHomeAtlasHydration(scope: scope, owner: owner) }
            }
            atlasHydrationScope = nil
            atlasHydrationOwner = nil
        }
        .environment(\.renderOwner, renderOwner)
        .onAppear {
            RenderCount.homeAppeared(renderOwner)
            signalFirstPaintAndWarmTransition(isWarm: model.isLoaded)
        }
        .onDisappear {
            RenderCount.homeDisappeared(renderOwner)
            presentationRefreshGate.suspend(lane: "home-discovery", key: discoveryPresentationKey)
            suspendHomeRequests()
            deferredDiscoveryAdmission.cancel()
            model.invalidate()
            MobileHomePosterAdmission.stop()
            if let scope = atlasHydrationScope, let owner = atlasHydrationOwner {
                Task { await state.invalidateHomeAtlasHydration(scope: scope, owner: owner) }
            }
            atlasHydrationScope = nil
            atlasHydrationOwner = nil
        }
    }

    private func suspendHomeRequests() {
        requestGate.suspend(lane: "home-load", key: discoveryConfigurationKey)
        requestGate.suspend(lane: "home-atlas", key: atlasConfigurationKey)
        requestGate.suspend(lane: "home-continue", key: continueConfigurationKey)
        requestGate.suspend(lane: "home-services", key: serviceConfigurationKey)
        requestGate.suspend(lane: "home-deep", key: deepCategoriesKey)
        requestGate.suspend(lane: "home-addon-read", key: addonReadConfigurationKey)
        serviceRetry.cancel()
        services.invalidate()
    }

    /// Web keeps the household player visible as its own compact remote above Continue Watching. Poster badges are
    /// useful context, but they are not a substitute for the live clock and transport controls.
    @ViewBuilder private var remotePlaybackWidget: some View {
        if context.isCurrent(in: state, library: library),
           let session = state.pairedLibrarySession, session.library === library,
           let playback = session.remoteActivity.first {
            let control = session.remotePlayback.flatMap { candidate in
                candidate.identifier == playback.identifier
                    && candidate.target.id == playback.target.id
                    && candidate.season == playback.season
                    && candidate.episode == playback.episode
                    && candidate.isControllable()
                    ? candidate : nil
            }
            MobileRemotePlaybackWidget(
                state: state, session: session, library: library,
                playback: playback, controlPlayback: control, showsContentTitle: true
            )
            .padding(.horizontal, horizontalInset)
        }
    }

    @ViewBuilder private var hero: some View {
        if !heroItems.isEmpty {
            let newEpisode = allowsDiscovery ? state.newEpisodes.first : nil
            MobileBillboard(
                state: state, library: library, items: Self.leading(newEpisode, in: heroItems, library: library),
                allowsDiscovery: allowsDiscovery, context: context, newEpisode: newEpisode
            )
        } else if allowsDiscovery {
            MobileArtworkSkeleton()
                .frame(height: MobileHomeGeometry.billboardHeight(
                    horizontalSizeClass, dynamicType: dynamicTypeSize
                ))
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 10) {
                        skeletonLine(width: 190, height: 28)
                        skeletonLine(width: 260, height: 14)
                    }
                    .padding(horizontalInset)
                    .padding(.bottom, 32)
                }
                .accessibilityLabel("Loading featured title")
        }
    }

    @ViewBuilder private var ownedRails: some View {
        let servicesAreCurrent = services.isCurrent(authority: serviceConfigurationKey)
        switch continueRail(continueRailSource, continueCells) {
        case .loading:
            MobileContinueWatchingPlaceholder(cardWidth: cardWidth)
        case .cells(let cells):
            MobileMediaRail(
                title: .fixed("shelf.continue_watching", "Continue Watching"), cells: cells,
                state: state, library: library, allowsDiscovery: allowsDiscovery,
                context: context, cardWidth: cardWidth,
                remoteActivity: remoteActivity, continueWatching: true
            )
            .equatable()
        case .absent:
            EmptyView()
        }
        followRail
        if let session = state.pairedLibrarySession, session.activeProfile?.role != .visitor,
           !session.jobDownloads.isEmpty {
            MobileHearthDownloadHomeLink(state: state, session: session, library: library)
        }
        if !library.watchlist.isEmpty {
            let source = MobileSavedRailSource(records: library.watchlist,
                                               sizes: episodeCollections.collections?.posterSeriesSizes ?? [:])
            MobileMediaRail(
                title: .fixed("shelf.watchlist", "Watchlist"),
                cells: watchlistRail(source) { MobileRailCell.cells(records: $0.records, showsProgress: false,
                                                                    sizes: $0.sizes) },
                state: state, library: library, allowsDiscovery: allowsDiscovery,
                context: context, cardWidth: cardWidth
            )
            .equatable()
        }
        airingRails
        if servicesAreCurrent, !services.picked.isEmpty {
            MobileServiceHomeRail(
                services: services.picked,
                state: state, library: library, context: context, cardWidth: cardWidth
            )
        }
        if servicesAreCurrent, !services.failedCountries.isEmpty {
            MobileHomeServicesFailure(
                failedCountries: services.failedCountries,
                retainsServices: !services.picked.isEmpty,
                isRetrying: services.isLoading,
                retry: retryServices
            )
            .padding(.horizontal, horizontalInset)
        }
    }

    private func retryServices() {
        let key = serviceConfigurationKey
        guard services.isCurrent(authority: key), !services.isLoading else { return }
        serviceRetry.start {
            await services.load(
                client: state.discoveryClient,
                preferences: state.pairedLibrarySession?.playbackPreferences,
                authority: key,
                retryFailuresOnly: true
            )
        }
    }

    /// What the followed titles brought (follows-v1), one card per title, newest first; each leaves once opened or
    /// played. Absent when there is nothing new.
    @ViewBuilder private var followRail: some View {
        let shown = state.followUpdates.row(state, library: library)
        if !shown.isEmpty {
            MobileMediaRail(
                title: .fixed("shelf.from_follows", "From Titles You Follow"),
                cells: MobileRailCell.cells(shown.map(\.item), captions: Dictionary(
                    shown.map { ($0.item.identifier, MobileFollowUpdatesModel.caption($0.event, locale: locale)) },
                    uniquingKeysWith: { first, _ in first })),
                state: state, library: library, allowsDiscovery: allowsDiscovery, context: context,
                cardWidth: cardWidth
            )
            .equatable()
        }
    }

    /// The followed series' schedule from den-atlas (`NewEpisodePolicy.comingUp`): each one's next episode or season
    /// premiere within a month, captioned with its date. Absent when there is none.
    @ViewBuilder private var airingRails: some View {
        let airing = allowsDiscovery ? state.followedAiring : [:]
        if !airing.isEmpty {
            // The followed series were named once by the pass, so a redraw builds no map of the whole library.
            let coming = NewEpisodePolicy.comingUpRow(airing, now: Date(), item: { state.followedItems[$0] })
                .map { ($0.item, $0.caption(locale: locale)) }
            if !coming.isEmpty {
                MobileMediaRail(
                    title: .fixed("shelf.coming_up", "Coming Up"),
                    cells: MobileRailCell.cells(coming.map(\.0), captions: Dictionary(
                        coming.map { ($0.0.identifier, $0.1) }, uniquingKeysWith: { first, _ in first })),
                    state: state, library: library, allowsDiscovery: allowsDiscovery, context: context,
                    cardWidth: cardWidth, comingUp: true
                )
                .equatable()
            }
        }
    }

    @ViewBuilder private var discoveryContent: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .loading:
            ForEach(0..<3, id: \.self) { _ in MobileShelfSkeleton(cardWidth: cardWidth) }
        case .loaded:
            let allCurated = discoveryPresentation.curated
            let admitted = MobileHomeDiscoveryComposition.admitted(
                limit: visibleDiscoveryRowCount, curated: allCurated.count, deep: deepCategories.count
            )
            let visibleShelves = Array(allCurated.prefix(admitted.curated))
            let scope = pickedServices.providerIDs
            ForEach(Array(visibleShelves.enumerated()), id: \.element.id) { index, shelf in
                MobileHomeCuratedRail(
                    shelf: shelf, providerIDs: scope, captions: comingCaptions(shelf),
                    state: state, library: library, allowsDiscovery: true,
                    context: context, cardWidth: cardWidth
                )
                .equatable()
                .onAppear {
                    guard visibleShelves.indices.contains(index + 1) else { return }
                    MobileHomePosterAdmission.admit(
                        visibleShelves[index + 1].items.prefix(8).compactMap {
                            MobilePosterCard.posterRequest(
                                $0, width: cardWidth, displayScale: displayScale
                            )
                        },
                        owner: aheadPosterAdmissionOwner
                    )
                }
            }
            ForEach(deepCategories.prefix(admitted.deep)) { category in
                MobileDiscoveryCategoryRail(
                    category: category, state: state, library: library,
                    context: context, cardWidth: cardWidth, hydrationScope: homeHydrationScope,
                    showsLoadingPlaceholder: true,
                    onFirstPageSettled: { id in
                        let inserted = settledDeepCategoryIDs.insert(id).inserted
                        if inserted, isNearDiscoveryTail { scheduleDiscoveryAdmission() }
                    }
                )
                .equatable()
            }
            if visibleDiscoveryRowCount < allCurated.count + deepCategories.count {
                Color.clear.frame(height: 1)
                    .accessibilityHidden(true)
            }
            if allCurated.isEmpty {
                discoveryUnavailable(
                    title: "Nothing to recommend yet",
                    message: "Pull to refresh when the discovery service is available."
                )
            }
        case .restricted:
            discoveryUnavailable(
                title: "Discovery unavailable for this profile",
                message: "Only this profile’s synced Continue Watching and Watchlist are shown."
            )
        case .failed(let cause):
            discoveryUnavailable(
                title: "Couldn’t load discovery",
                message: "Your synced library is still available. Try the recommendations again.",
                cause: cause
            ) {
                Task { await loadDiscovery() }
            }
        }
    }

    /// Coming Soon names the day and service on each card (`HomeReleases.comingCaption`); other rows keep the year.
    private func comingCaptions(_ shelf: DiscoveryShelf) -> [MediaIdentifier: String] {
        guard shelf.id == HomeReleases.comingSoonRowID else { return [:] }
        let services = model.comingServices
        return Dictionary(shelf.items.compactMap { item in
            HomeReleases.comingCaption(item, services: services[item.identifier] ?? [], locale: locale)
                .map { (item.identifier, $0.text) }
        }, uniquingKeysWith: { first, _ in first })
    }

    private func admitMoreDiscoveryRowsIfReady() {
        let curatedCount = discoveryPresentation.curated.count
        let admitted = MobileHomeDiscoveryComposition.admitted(
            limit: visibleDiscoveryRowCount, curated: curatedCount, deep: deepCategories.count
        )
        guard visibleDiscoveryRowCount < curatedCount + deepCategories.count else { return }
        let nextLimit: Int
        if admitted.curated < curatedCount {
            // Parent-fed shelves already have their first page, but preserve web's two-row mounting cadence.
            nextLimit = min(curatedCount, visibleDiscoveryRowCount + 2)
        } else {
            let deepTarget = MobileHomeDiscoveryComposition.deepPrefetchTarget(
                admittedDeepCount: admitted.deep, deepCategories: deepCategories,
                settled: settledDeepCategoryIDs
            )
            nextLimit = curatedCount + deepTarget
        }
        guard nextLimit > visibleDiscoveryRowCount else { return }
        let span = Perf.begin("home: scroll row admission")
        visibleDiscoveryRowCount = nextLimit
        Perf.end(span, "through \(visibleDiscoveryRowCount)")
    }

    /// A four-row I/O window often settles in one short burst. Publishing a new LazyVStack shape for each answer
    /// made Home mount rows one at a time and forced repeated full graph layout. One frame-paced publication adds
    /// all capacity released by the burst while preserving the same maximum of four unsettled row requests.
    private func scheduleDiscoveryAdmission() {
        deferredDiscoveryAdmission.schedule(after: .milliseconds(40)) {
            guard isNearDiscoveryTail else { return }
            admitMoreDiscoveryRowsIfReady()
        }
    }

    /// The billboard with the new episode's series as its first slide, and no other copy of it.
    private static func leading(_ newEpisode: NewEpisode?, in items: [MediaItem], library: LibraryModel) -> [MediaItem] {
        guard let newEpisode else { return items }
        let series = items.first { $0.identifier == newEpisode.identifier }
            ?? library.record(newEpisode.identifier)?.displayItem
            ?? MediaItem(identifier: newEpisode.identifier, title: newEpisode.title, overview: "", posterPath: nil,
                         backdropPath: nil, voteAverage: 0, releaseDate: nil)
        return [series] + items.filter { $0.identifier != newEpisode.identifier }
    }

    private var expectsEpisodeStore: Bool {
        state.localEpisodes != nil
            || state.pairedLibrarySession?.episodes != nil
            || (!state.isContinuingLocally && state.pairedLibrarySession?.library === library)
    }

    private var continueRailSource: MobileContinueRailSource {
        MobileContinueRailSource(
            hasEpisodeStore: expectsEpisodeStore,
            collections: episodeCollections.collections, kept: keptContinue,
            titleRecords: library.continueWatching, newEpisodes: state.newEpisodes, locale: locale,
            presentationRevision: library.presentationRevision
        )
    }

    /// The Continue Watching rail from its source, as `continueSlot` resolves it.
    private func continueCells(_ source: MobileContinueRailSource) -> MobileContinueRail {
        let slot = MobileHomeContinueSlot.resolve(
            hasEpisodeStore: source.hasEpisodeStore, fresh: source.collections.map(savedContinue),
            kept: source.kept.map(permittedContinue),
            titleRecords: source.titleRecords.filter { library.permitsPresentation($0.id) }
        )
        switch slot {
        case .loading: return .loading
        case .absent: return .absent
        case .records(let value):
            let rail = continuing(value)
            return .cells(MobileRailCell.cells(
                records: rail.records, showsProgress: true, captions: rail.subtitles,
                sizes: source.collections?.posterSeriesSizes ?? [:],
                resume: source.collections?.resumeEpisodes ?? [:]
            ))
        }
    }

    /// Continue Watching with every series that has a new episode out first, captioned "New episode · S2E1".
    private func continuing(_ value: SavedContinueWatching) -> (records: [LibraryRecord], subtitles: [MediaIdentifier: String]) {
        let new = Dictionary(state.newEpisodes.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        guard !new.isEmpty else { return (value.records, value.subtitles) }
        var subtitles = value.subtitles
        for (id, episode) in new {
            subtitles[id] = MobileLocalization.format("New episode · %@", locale: locale, episode.code)
        }
        let records = value.records.filter { new[$0.id] != nil } + value.records.filter { new[$0.id] == nil }
        return (records, subtitles)
    }

    private var heroItems: [MediaItem] {
        if !discoveryPresentation.hero.isEmpty { return discoveryPresentation.hero }
        switch model.phase {
        case .failed, .restricted:
            // Discovery can be unavailable while the synchronized library is already complete. Keep the owned-
            // title offline fallback, but never show it during normal personalized loading (which would flash).
            return (continueWatching + library.watchlist).map(\.displayItem).prefix(40).map { $0 }
        case .idle, .loading, .loaded:
            return []
        }
    }

    private var continueWatching: [LibraryRecord] {
        if case .records(let value) = continueSlot { return value.records }
        return []
    }

    private var continueSlot: MobileHomeContinueSlot {
        MobileHomeContinueSlot.resolve(
            hasEpisodeStore: expectsEpisodeStore,
            fresh: episodeCollections.collections.map(savedContinue),
            kept: keptContinue.map(permittedContinue),
            titleRecords: library.continueWatching.filter { library.permitsPresentation($0.id) }
        )
    }

    private var continueConfigurationKey: String {
        context.authority + ":" + continuePolicy + ":"
            + episodeCollections.configurationKey(state: state, library: library)
    }

    /// Key for `checkNewEpisodes` — excludes `state.airingRevision` so committing airing schedules never cancels
    /// the in-flight pass before source resolution finishes.
    private var newEpisodeConfigurationKey: String {
        let hasEpisodes = state.isContinuingLocally
            ? state.localEpisodes != nil
            : (state.pairedLibrarySession?.library === library && state.pairedLibrarySession?.episodes != nil)
        return "\(context.authority):\(continuePolicy):\(library.contentRevision):\(hasEpisodes)"
    }

    private var continuePolicy: String {
        guard let session = state.pairedLibrarySession else { return "local" }
        let policy = session.activeProfile?.policy
        // Saved rows use the exact profile, policy and Kid-approval digest. The process-local revision changes again
        // during cached→fresh startup even when that authority is identical, which would hide a valid saved page.
        return "scope=\(session.metadataPresentationCacheScope)"
            + "&age=\(policy?.maximumAge.map(String.init) ?? "-")"
            + "&unknown=\(policy?.unknownRatings.rawValue ?? "allow")"
    }

    private var savedContinueWatching: SavedContinueWatchingStore {
        let policy = continuePolicy
        let lease = state.pairedLibrarySession?.savedPresentationWriteLease()
        return SavedContinueWatchingStore(
            profile: "mobile:" + context.authority, policy: policy,
            currentPolicy: { lease?.isCurrent == false ? "retired" : policy }, writeLease: lease
        )
    }

    private func refreshContinueWatching(loadSaved: Bool = true) async {
        let span = Perf.begin("home: Continue Watching projection")
        defer { Perf.end(span, loadSaved ? "saved then fresh" : "fresh") }
        let expected = context
        state.hydrateCachedNewEpisodes(library: library, context: expected)
        let store = savedContinueWatching
        let joinedOpening = loadSaved ? await applyOpeningSnapshot() : false
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library) else { return }
        if loadSaved, !joinedOpening, keptContinue == nil, episodeCollections.collections == nil {
            let saved = await store.load()
            guard expected.isCurrent(in: state, library: library), !Task.isCancelled,
                  presentationActivity.allowsWork else { return }
            if keptContinue != saved { keptContinue = saved }
        }

        await state.hydrateCachedAiringIfNeeded(library: library, context: expected)
        guard expected.isCurrent(in: state, library: library), !Task.isCancelled,
              presentationActivity.allowsWork else { return }
        await episodeCollections.refresh(state: state, library: library, context: expected)
        guard expected.isCurrent(in: state, library: library), !Task.isCancelled,
              presentationActivity.allowsWork,
              let collections = episodeCollections.collections else { return }
        let fresh = savedContinue(collections)
        if keptContinue != fresh { keptContinue = fresh }
        await store.save(fresh)
    }

    /// A series waiting for its next episode is captioned with when that is out ("Out Fri 6 Nov"), the rest with
    /// the episode they continue at.
    private func savedContinue(_ collections: EpisodeLibraryCollections) -> SavedContinueWatching {
        let subtitles = Dictionary(uniqueKeysWithValues: collections.episodeContinue.map {
            ($0.id, $0.upcoming?.text(locale: locale) ?? "S\($0.target.episode.season) · E\($0.target.episode.episode)")
        })
        return permittedContinue(SavedContinueWatching(records: collections.continueWatching, subtitles: subtitles))
    }

    /// Cached and episode-derived rows can outlive their exact-title authority for a frame while their replacement
    /// projection is built. Filter at the render boundary so a revoked episode-only series disappears synchronously.
    private func permittedContinue(_ value: SavedContinueWatching) -> SavedContinueWatching {
        MobileHomeContinueAuthorization.filtered(value, permits: library.permitsPresentation)
    }

    private func skeletonLine(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: height / 2)
            .fill(MobileTheme.line)
            .frame(width: width, height: height)
    }

    private func discoveryUnavailable(
        title: String,
        message: String,
        cause: DenErrorCause? = nil,
        retry: (() -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(MobileLocalization.string(title, locale: locale),
                  systemImage: "sparkles.rectangle.stack")
                .font(.headline)
            if let cause {
                Text(verbatim: cause.message(locale: locale))
                    .font(.subheadline)
            }
            Text(MobileLocalization.string(message, locale: locale))
                .font(.subheadline)
                .foregroundStyle(MobileTheme.muted)
            if let retry {
                Button("Try Again", action: retry)
                    .buttonStyle(.bordered)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
        .padding(.horizontal, horizontalInset)
    }

    private func loadDiscovery() async {
        let expected = context
        retainDiscoveryPolicyIfFresh()
        let joinedOpening = await applyOpeningSnapshot()
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library) else { return }
        // When saved shelves are already on screen and the profile has picked services whose directory is still
        // resolving, skip the throwaway unscoped fetch — `discoveryConfigurationKey` runs one scoped fetch as soon
        // as `services.load` completes.
        let hasPendingServicePicks = !(state.pairedLibrarySession?.playbackPreferences?.servicePicks.isEmpty ?? true)
            && !servicesSettled
        if case .loaded = model.phase, hasPendingServicePicks { return }
        // Scoped as on tvOS: every pick in every country, with its tier variants.
        let picked = pickedServices
        let charts = state.homeServiceCharts()
        await model.load(
            client: state.discoveryClient, allowsDiscovery: allowsDiscovery,
            preferences: state.pairedLibrarySession?.playbackPreferences,
            hidingWatchedWith: library,
            saved: joinedOpening ? nil : savedShelves,
            reportsLaunch: true,
            providerIDs: picked.providerIDs,
            releases: { await HomeReleases.load(services: picked, charts: charts) },
            isCurrent: {
                expected.isCurrent(in: state, library: library) && presentationActivity.allowsWork
            }
        )
    }

    private var savedShelves: SavedShelfStore {
        let policy = discoveryPolicyKey
        let lease = state.pairedLibrarySession?.savedPresentationWriteLease()
        return SavedShelfStore(profile: "mobile:" + context.authority, surface: .home,
                               policy: policy,
                               currentPolicy: { lease?.isCurrent == false ? "retired" : policy },
                               writeLease: lease)
    }

    private var savedAtlasShelves: SavedShelfStore {
        let policy = discoveryPolicyKey
        let lease = state.pairedLibrarySession?.savedPresentationWriteLease()
        return SavedShelfStore(profile: "mobile:" + context.authority, surface: .homeAtlas,
                               policy: policy,
                               currentPolicy: { lease?.isCurrent == false ? "retired" : policy },
                               writeLease: lease)
    }

    private struct PreparedAtlasLibrary: Sendable {
        let records: [LibraryRecord]
        let seeds: [HomePersonalRows.Seed]
    }

    nonisolated private static func prepareAtlasLibrary(_ records: [LibraryRecord]) -> PreparedAtlasLibrary? {
        guard !Task.isCancelled else { return nil }
        let sorted = HomePersonalRows.byRecency(records)
        guard !Task.isCancelled else { return nil }
        return PreparedAtlasLibrary(records: sorted, seeds: HomePersonalRows.seeds(sorted))
    }

    // Session retention, saved presentation and fresh Atlas reconciliation intentionally share one fenced publish.
    // swiftlint:disable:next function_body_length
    private func loadAtlas(hydrationScope: String) async {
        guard allowsDiscovery, presentationActivity.allowsWork else { return }
        let expected = context
        retainDiscoveryPolicyIfFresh()
        let joinedOpening = await applyOpeningSnapshot()
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library) else { return }
        let span = Perf.begin("home: Atlas saved then fresh")
        defer { Perf.end(span, "\(atlas.shelves.count) row(s)") }
        let store = savedAtlasShelves
        if !joinedOpening, atlas.shelves.isEmpty, let kept = await store.load(), !kept.isEmpty,
           expected.isCurrent(in: state, library: library), !Task.isCancelled,
           presentationActivity.allowsWork {
            let taxonomy = MobileAtlasTaxonomyRetention.opening(
                authority: context.authority, policy: discoveryPolicyKey
            )
            atlas = MobileAtlasContent(
                featured: MobileBillboardRetention.opening(
                    authority: context.authority, policy: discoveryPolicyKey
                ),
                shelves: kept, subgenres: taxonomy.subgenres, moods: taxonomy.moods
            )
            atlasPresentationRevision &+= 1
        }
        let records = library.allActiveRecords
        let preparation = Task.detached(priority: .userInitiated) {
            Self.prepareAtlasLibrary(records)
        }
        let prepared = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        await MobilePresentationWorkAudit.waitBeforeNetwork(surface: "home-atlas")
        guard let prepared, !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library) else { return }
        let request = MobileAtlasHomeRequest(
            surface: .home, hydrationScope: hydrationScope,
            records: prepared.records,
            services: state.pairedLibrarySession?.playbackPreferences?.servicePicks ?? [],
            hide: atlasHide,
            personal: prepared.seeds
        )
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library) else { return }
        MobilePresentationWorkAudit.record(.resolve, surface: "home-atlas")
        guard let loaded = await state.atlasHome(request), !Task.isCancelled,
              presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library) else { return }
        guard loaded != atlas else { return }
        atlas = loaded
        atlasPresentationRevision &+= 1
        await store.save(loaded.shelves, heroShelfID: nil)
        MobileAtlasTaxonomyRetention.keep(
            subgenres: loaded.subgenres, moods: loaded.moods,
            authority: context.authority, policy: discoveryPolicyKey
        )
        if !loaded.featured.isEmpty {
            MobileBillboardRetention.keep(
                loaded.featured, authority: context.authority, policy: discoveryPolicyKey
            )
        }
#if DEBUG
        let coreCount = if case .loaded(let shelves) = model.phase { shelves.count } else { 0 }
        state.recordAtlasHomeComposition(
            categoryCount: deepCategories.count,
            leadingCount: loaded.shelves.count + coreCount
        )
#endif
    }

    /// Joins the composition root's one saved-presentation read. Every launch lane calls this before consulting
    /// its own store, so Home, Atlas and Continue never decode the same files in parallel.
    @discardableResult
    private func applyOpeningSnapshot() async -> Bool {
        let expected = context
        let expectedPolicy = discoveryPolicyKey
        let opening = await state.openingHomeSnapshot()
        await MobilePresentationWorkAudit.waitBeforePublication(surface: "home-opening")
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library),
              let opening,
              opening.authority == expected.authority,
              opening.discoveryPolicy == expectedPolicy else { return false }
        model.seed(opening.shelves)
        if (atlas.featured.isEmpty && !opening.billboard.isEmpty)
            || (atlas.shelves.isEmpty && !opening.atlasShelves.isEmpty) {
            atlas = MobileAtlasContent(
                featured: atlas.featured.isEmpty ? opening.billboard : atlas.featured,
                shelves: atlas.shelves.isEmpty ? opening.atlasShelves : atlas.shelves,
                subgenres: atlas.subgenres, moods: atlas.moods
            )
            atlasPresentationRevision &+= 1
        }
        if keptContinue == nil { keptContinue = opening.continuing }
        MobilePresentationWorkAudit.record(.publish, surface: "home-opening")
        return true
    }

    private var atlasHide: RecommendRequest.Hide {
        let preferences = state.pairedLibrarySession?.playbackPreferences
        return RecommendRequest.Hide(
            minYear: preferences?.minimumReleaseYear,
            genres: preferences?.excludedGenreIDs.sorted() ?? [],
            languages: preferences?.excludedLanguages.sorted() ?? [],
            anime: preferences?.hideAnime ?? false
        )
    }

    private struct DiscoveryPresentation: Sendable, Equatable {
        let curated: [DiscoveryShelf]
        let hero: [MediaItem]
    }

    private var discoveryPresentationKey: String {
        "\(model.publicationRevision):\(atlasPresentationRevision):\(library.contentRevision):\(discoveryPolicyKey)"
    }

    private func refreshDiscoveryPresentation(key: String) async -> Bool {
        let expected = context
        let core: [DiscoveryShelf]
        if case .loaded(let shelves) = model.phase { core = shelves } else { core = [] }
        let ranked = atlas.shelves
        let featured = atlas.featured
        let authority = context.authority
        let policy = discoveryPolicyKey
        let preferences = state.pairedLibrarySession?.playbackPreferences
        let watched = Set(library.watched.map(\.id))
        MobilePresentationWorkAudit.record(.derivedBuild, surface: "home")
        let task = Task.detached(priority: .userInitiated) {
            let retained = MobileBillboardRetention.opening(authority: authority, policy: policy)
            return Self.prepareDiscoveryPresentation(
                core: core, ranked: ranked, featured: featured, retained: retained,
                preferences: preferences, watched: watched
            )
        }
        let prepared = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard let prepared, !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library),
              key == discoveryPresentationKey else { return false }
        if discoveryPresentation != prepared { discoveryPresentation = prepared }
        return true
    }

    // Pure worker input stays explicit so detached presentation work cannot reach observable state.
    // swiftlint:disable:next function_parameter_count
    nonisolated private static func prepareDiscoveryPresentation(
        core: [DiscoveryShelf], ranked: [DiscoveryShelf], featured: [MediaItem], retained: [MediaItem],
        preferences: PairedPlaybackPreferences?, watched: Set<MediaIdentifier>
    ) -> DiscoveryPresentation? {
        guard !Task.isCancelled else { return nil }
        func visible(_ items: [MediaItem]) -> [MediaItem] {
            PairedPlaybackPreferences.visibleDiscovery(items, preferences: preferences) { watched.contains($0) }
        }
        func shelves(_ source: [DiscoveryShelf]) -> [DiscoveryShelf] {
            source.compactMap { shelf in
                let items = visible(shelf.items)
                return items.isEmpty ? nil : DiscoveryShelf(id: shelf.id, heading: shelf.heading, items: items)
            }
        }
        let visibleCore = shelves(core)
        guard !Task.isCancelled else { return nil }
        let visibleRanked = shelves(ranked)
        guard !Task.isCancelled else { return nil }
        // Coming Soon titles cannot be played yet, so they never fill the billboard.
        let live = visible(featured + visibleCore.lazy.filter { $0.id != HomeReleases.comingSoonRowID }.flatMap(\.items))
        guard !Task.isCancelled else { return nil }
        var seen = Set<MediaIdentifier>()
        let hero = (live.isEmpty ? visible(retained) : live).filter {
            seen.insert($0.identifier).inserted
        }.prefix(40)
        guard !Task.isCancelled else { return nil }
        return DiscoveryPresentation(
            curated: MobileHomeDiscoveryComposition.stableRows(
                core: visibleCore, atlas: visibleRanked, coreSettled: true
            ),
            hero: Array(hero)
        )
    }

    /// Apple TV's complete Movies and Series tails, interleaved for Home. LazyVStack ensures only rows near
    /// the viewport perform I/O, so preserving the full shared catalog does not slow first paint.
    private var deepCategoriesKey: String {
        let curatedRowIDs: [String]
        if case .loaded(let shelves) = model.phase {
            curatedRowIDs = (atlas.shelves + shelves).map(\.id)
        } else {
            curatedRowIDs = atlas.shelves.map(\.id)
        }
        return "\(library.tasteFingerprint):\(discoveryPolicyKey):"
            + curatedRowIDs.joined(separator: ",") + ":"
            + atlas.subgenres.sorted().joined(separator: ",") + ":"
            + atlas.moods.sorted().joined(separator: ",")
    }

    private func refreshDeepCategories() async {
        let expected = context
        let key = deepCategoriesKey
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library) else { return }
        let records = library.allActiveRecords
        let year = Calendar.current.component(.year, from: Date())
        let minimumYear = state.pairedLibrarySession?.playbackPreferences?.minimumReleaseYear
        let curatedRowIDs: Set<String>
        if case .loaded(let shelves) = model.phase {
            curatedRowIDs = Set((atlas.shelves + shelves).map(\.id))
        } else {
            curatedRowIDs = Set(atlas.shelves.map(\.id))
        }
        let subgenres = atlas.subgenres
        let moods = atlas.moods
        let preparation = Task.detached(priority: .userInitiated) {
            DiscoveryCatalog.homeCategories(
                currentYear: year,
                preferredGenreIDs: LibraryInsights.homeGenres(records),
                subgenreLabels: subgenres, moodLabels: moods,
                minYear: minimumYear, curatedRowIDs: curatedRowIDs
            )
        }
        let loaded = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library), key == deepCategoriesKey,
              loaded != deepCategories else { return }
        deepCategories = loaded
    }

    private var atlasConfigurationKey: String {
        // The installed addons themselves: Atlas depends on which hosts are installed, not on pinned keys.
        let addons = state.pairedLibrarySession?.installedAddons.map { "\($0.id)@\($0.host)" }.sorted()
            .joined(separator: ",") ?? "local"
        // Display hydration updates title/poster metadata one record at a time. Atlas depends on taste, not
        // artwork; LibraryModel computes this fingerprint off-main only when a library publication arrives.
        return "\(context.authority):\(addons):\(library.tasteFingerprint):\(discoveryPolicyKey)"
    }

    private var servicesSettled: Bool {
        services.isCurrent(authority: serviceConfigurationKey) && !services.isLoading
    }

    private var discoveryConfigurationKey: String {
        "\(context.authority):\(context.library):\(discoveryPolicyKey):"
            + "\(servicesSettled ? "settled" : "pending"):"
            + pickedServices.map(\.id).joined(separator: ",")
    }

    /// The picked services once their directory has resolved for the current picks; empty until then.
    private var pickedServices: [ServiceDirectory.Resolved] {
        services.isCurrent(authority: serviceConfigurationKey) ? services.picked : []
    }

    private var serviceConfigurationKey: String {
        let preferences = state.pairedLibrarySession?.playbackPreferences
        let region = preferences?.watchRegion ?? Locale.current.region?.identifier ?? "US"
        return MobileHomeServicePresentation.authority(
            viewer: context.authority, libraryIdentity: context.library,
            region: region, picks: preferences?.servicePicks ?? []
        )
    }

    private var discoveryPolicyKey: String {
        guard let preferences = state.pairedLibrarySession?.playbackPreferences else {
            let retained = MobileHomeDiscoveryPolicyRetention.opening(
                authority: context.authority, metadataPolicy: continuePolicy
            )
            if let retained, retained.hasPrefix(continuePolicy + "&") { return retained }
            return continuePolicy + ":preferences-pending"
        }
        return continuePolicy + "&" + preferences.discoveryPolicyFragment
    }

    private func retainDiscoveryPolicyIfFresh() {
        guard state.pairedLibrarySession?.playbackPreferences != nil else { return }
        MobileHomeDiscoveryPolicyRetention.keep(
            discoveryPolicyKey, authority: context.authority, metadataPolicy: continuePolicy
        )
    }

}
