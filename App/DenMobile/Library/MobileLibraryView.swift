import DenKit
import DenLibraryClient
import Observation
import SwiftUI
// swiftlint:disable file_length

/// One immutable render input for Library. Expensive filtering, sorting and month grouping happen once when its
/// revision key changes instead of every time SwiftUI asks for `body` (which can be many times in one frame).
struct MobileLibraryPresentationSnapshot: Equatable, Sendable {
    var source: [LibraryRecord] = []
    var resume: [LibraryRecord] = []
    var watched: [LibraryRecord] = []
    var shown: [LibraryRecord] = []
    var shownResume: [LibraryRecord] = []
    var shownWatched: [LibraryRecord] = []
    var shownGroups: [LibraryWatchedGroup] = []
    var watchedGroups: [LibraryWatchedGroup] = []
    var shownTotal = 0
    var resumeTotal = 0
    var watchedTotal = 0
    var hasFilterChoices = false

    // swiftlint:disable:next function_parameter_count
    nonisolated static func build(
        watchlist: [LibraryRecord], titleWatched: [LibraryRecord], titleResume: [LibraryRecord],
        episodeCollections: EpisodeLibraryCollections?, isWatchedCollection: Bool,
        includesResume: Bool, includesWatched: Bool, query: String,
        filter: LibraryMediaFilter, sort: LibrarySortOrder,
        permittedEpisodeIDs: Set<MediaIdentifier>? = nil
    ) -> Self {
        let episodeCollections = episodeCollections.map {
            presentationFiltered($0, permittedIDs: permittedEpisodeIDs)
        }
        let resume = episodeCollections?.continueWatching ?? titleResume
        let watched = episodeCollections?.watched ?? titleWatched
        let source: [LibraryRecord]
        if isWatchedCollection {
            source = watched
        } else {
            source = LibraryCollectionPresentation.saved(watchlist)
        }
        let shownAll = LibraryCollectionPresentation.records(source, query: query, filter: filter, sort: sort)
        guard !Task.isCancelled else { return Self() }
        let resumeAll = includesResume
            ? LibraryCollectionPresentation.records(resume, query: query, filter: filter, sort: sort) : []
        guard !Task.isCancelled else { return Self() }
        let watchedAll = includesWatched
            ? LibraryCollectionPresentation.records(watched, query: query, filter: filter, sort: sort) : []
        guard !Task.isCancelled else { return Self() }
        let shown = shownAll
        let shownResume = resumeAll
        let shownWatched = watchedAll
        return Self(
            source: source, resume: resume, watched: watched, shown: shown,
            shownResume: shownResume, shownWatched: shownWatched,
            shownGroups: isWatchedCollection && sort == .recent
                ? LibraryCollectionPresentation.watchedGroups(shown) : [],
            watchedGroups: LibraryCollectionPresentation.watchedGroups(shownWatched),
            shownTotal: shownAll.count, resumeTotal: resumeAll.count, watchedTotal: watchedAll.count,
            hasFilterChoices: LibraryMediaFilter.hasChoices(
                source + (includesResume ? resume : []) + (includesWatched ? watched : [])
            )
        )
    }

    /// Episode rows can outlive their title-library counterpart. Apply the exact profile allow-list to every
    /// episode-derived record and auxiliary map before any of them become immutable Library render input.
    nonisolated private static func presentationFiltered(
        _ collections: EpisodeLibraryCollections, permittedIDs: Set<MediaIdentifier>?
    ) -> EpisodeLibraryCollections {
        guard let permittedIDs else { return collections }
        return EpisodeLibraryCollections(
            continueRow: collections.continueRow.restricted(to: permittedIDs),
            titleWatched: collections.watched.filter { permittedIDs.contains($0.id) },
            episodeHistory: collections.episodeHistory.filter { permittedIDs.contains($0.id) },
            posterSeriesSizes: collections.posterSeriesSizes.filter { permittedIDs.contains($0.key) },
            markedSeries: collections.markedSeries.intersection(permittedIDs)
        )
    }
}

@MainActor
@Observable
final class MobileLibraryPresentationModel {
    static let initialPrimaryLimit = 48
    static let initialResumeLimit = 24
    static let initialWatchedLimit = 48

    nonisolated static func requestKey(buildKey: String, restoreRevision: Int) -> String {
        "\(buildKey)|restore=\(restoreRevision)"
    }
    private(set) var snapshot = MobileLibraryPresentationSnapshot()
    private(set) var buildCount = 0
    private var generation = 0
    private var appliedKey: String?
    private var appliedBuildKey: String?
    private var appliedPermittedEpisodeIDs: Set<MediaIdentifier>?
    private var appliedIdentity: String?
    private var filteredRequestKey: String?
    private var filteredBuildKey: String?
    private var filteredSnapshot = MobileLibraryPresentationSnapshot()
    private var buildTask: Task<MobileLibraryPresentationSnapshot, Never>?
    private var base = MobileLibraryPresentationSnapshot()
    private var primaryLimit = initialPrimaryLimit
    private var resumeLimit = initialResumeLimit
    private var watchedLimit = initialWatchedLimit
    private(set) var isReady = false

#if DEBUG
    var beforeSnapshotPublication: (() async -> Void)?
#endif

    func snapshot(for identity: String, requestKey: String) -> MobileLibraryPresentationSnapshot {
        appliedIdentity == identity && appliedKey == requestKey ? snapshot : MobileLibraryPresentationSnapshot()
    }

    func snapshot(
        for identity: String, requestKey: String, buildKey: String,
        permits: (MediaIdentifier) -> Bool
    ) -> MobileLibraryPresentationSnapshot {
        guard appliedIdentity == identity, appliedBuildKey == buildKey else {
            return MobileLibraryPresentationSnapshot()
        }
        guard appliedKey != requestKey else { return snapshot }
        if filteredRequestKey == requestKey, filteredBuildKey == buildKey { return filteredSnapshot }
        return snapshot.filteringRenderedContent(permits: permits)
    }

    /// Memoize the bounded fail-closed render after SwiftUI observes an exact authority replacement. The first body
    /// is filtered synchronously above; later bodies reuse this value while any relevant detached rebuild finishes.
    func cachePresentationFilter(
        for identity: String, requestKey: String, buildKey: String,
        permits: (MediaIdentifier) -> Bool
    ) {
        guard appliedIdentity == identity, appliedBuildKey == buildKey,
              appliedKey != requestKey else { return }
        filteredSnapshot = snapshot.filteringRenderedContent(permits: permits)
        filteredRequestKey = requestKey
        filteredBuildKey = buildKey
    }

    func isReady(for identity: String, buildKey: String? = nil) -> Bool {
        guard appliedIdentity == identity, isReady else { return false }
        return buildKey == nil || appliedBuildKey == buildKey
    }

    @discardableResult
    // swiftlint:disable:next function_parameter_count function_body_length
    func rebuild(
        key: String, buildKey suppliedBuildKey: String? = nil,
        identity: String, watchlist: [LibraryRecord], watched: [LibraryRecord], resume: [LibraryRecord],
        episodeCollections: EpisodeLibraryCollections?, isWatchedCollection: Bool,
        includesResume: Bool, includesWatched: Bool, query: String,
        filter: LibraryMediaFilter, sort: LibrarySortOrder,
        permittedEpisodeIDs: Set<MediaIdentifier>? = nil
    ) async -> Bool {
        guard key != appliedKey else { return true }
        if appliedIdentity != identity {
            resetWindowLimits()
            snapshot = MobileLibraryPresentationSnapshot()
            publishReady(false)
            appliedKey = nil
            appliedBuildKey = nil
            appliedPermittedEpisodeIDs = nil
            filteredRequestKey = nil
            filteredBuildKey = nil
            appliedIdentity = identity
        }
        let buildKey = suppliedBuildKey ?? key
        if appliedBuildKey == buildKey, appliedPermittedEpisodeIDs == permittedEpisodeIDs {
            // Exact authority changed, but none of this Library surface's title/episode inputs did. Stamp the fresh
            // request synchronously and keep the immutable projection; unrelated approval edits perform zero build.
            appliedKey = key
            filteredRequestKey = nil
            filteredBuildKey = nil
            return true
        }
        generation &+= 1
        let requestedGeneration = generation
        buildTask?.cancel()
        let span = Perf.begin("mobile watchlist settled")
        let firstContent = !isReady ? Perf.begin("mobile watchlist first content") : nil
        let task = Task.detached(priority: .userInitiated) {
            MobileLibraryPresentationSnapshot.build(
                watchlist: watchlist, titleWatched: watched, titleResume: resume,
                episodeCollections: episodeCollections, isWatchedCollection: isWatchedCollection,
                includesResume: includesResume, includesWatched: includesWatched, query: query,
                filter: filter, sort: sort, permittedEpisodeIDs: permittedEpisodeIDs
            )
        }
        buildTask = task
        let built = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard requestedGeneration == generation, !Task.isCancelled else {
            Perf.discard(span)
            if let firstContent { Perf.discard(firstContent) }
            return false
        }
#if DEBUG
        await beforeSnapshotPublication?()
#endif
        await MobilePresentationWorkAudit.waitBeforePublication(surface: "library")
        guard requestedGeneration == generation, !Task.isCancelled else {
            Perf.discard(span)
            if let firstContent { Perf.discard(firstContent) }
            return false
        }
        Perf.end(span, "source \(built.source.count) visible \(built.shown.count)")
        buildCount &+= 1
        MobilePresentationWorkAudit.record(.derivedBuild, surface: "library")
        appliedKey = key
        appliedBuildKey = buildKey
        appliedPermittedEpisodeIDs = permittedEpisodeIDs
        filteredRequestKey = nil
        filteredBuildKey = nil
        base = built
        publishWindow()
        if let firstContent { Perf.end(firstContent, "immutable presentation published") }
        ScreenMetrics.completeTransition(for: .watchlist, detail: "published")
        publishReady(true)
        return true
    }

    func setWindow(primary: Int, resume: Int, watched: Int) {
        guard primary != primaryLimit || resume != resumeLimit || watched != watchedLimit else { return }
        primaryLimit = primary
        resumeLimit = resume
        watchedLimit = watched
        publishWindow()
    }

    func suspend() {
        generation &+= 1
        buildTask?.cancel()
        buildTask = nil
    }

    private func resetWindowLimits() {
        primaryLimit = Self.initialPrimaryLimit
        resumeLimit = Self.initialResumeLimit
        watchedLimit = Self.initialWatchedLimit
    }

    private func publishWindow() {
        var next = base
        next.shown = Array(base.shown.prefix(primaryLimit))
        next.shownResume = Array(base.shownResume.prefix(resumeLimit))
        next.shownWatched = Array(base.shownWatched.prefix(watchedLimit))
        next.shownGroups = LibraryCollectionPresentation.watchedGroups(next.shown)
        next.watchedGroups = LibraryCollectionPresentation.watchedGroups(next.shownWatched)
        filteredRequestKey = nil
        filteredBuildKey = nil
        if next != snapshot { snapshot = next }
    }

    private func publishReady(_ ready: Bool) {
        if isReady != ready { isReady = ready }
    }
}

private extension MobileLibraryPresentationSnapshot {
    /// Authority replacement is observed in `body`, before the replacement detached build can finish. Filter only
    /// the bounded rendered windows here; a 10k-title Library never re-filters its full source for an unrelated edit.
    func filteringRenderedContent(
        permits: (MediaIdentifier) -> Bool
    ) -> MobileLibraryPresentationSnapshot {
        let nextShown = shown.filter { permits($0.id) }
        let nextResume = shownResume.filter { permits($0.id) }
        let nextWatched = shownWatched.filter { permits($0.id) }
        guard nextShown.count != shown.count || nextResume.count != shownResume.count
                || nextWatched.count != shownWatched.count else { return self }
        var next = self
        next.shown = nextShown
        next.shownResume = nextResume
        next.shownWatched = nextWatched
        next.shownGroups = LibraryCollectionPresentation.watchedGroups(nextShown)
        next.watchedGroups = LibraryCollectionPresentation.watchedGroups(nextWatched)
        // Until the exact replacement lands, do not advertise or paginate toward counts that include a retired row.
        next.shownTotal = nextShown.count
        next.resumeTotal = nextResume.count
        next.watchedTotal = nextWatched.count
        next.hasFilterChoices = LibraryMediaFilter.hasChoices(nextShown + nextResume + nextWatched)
        return next
    }
}

/// The touch-native counterpart of the web and Apple TV Watchlist page: resume first, saved titles, then history.
/// Compact devices can switch collections in place; regular iPad exposes them as separate sidebar destinations.
struct MobileLibraryView: View {
    let state: MobileAppState
    let library: LibraryModel
    @State private var collection = MobileLibraryCollection.watchlist
    @Environment(\.locale) private var locale

    var body: some View {
        MobileLibraryCollectionView(state: state, library: library, collection: collection, includesResume: true)
            .safeAreaInset(edge: .top, spacing: 0) {
                MobileValueTabs(
                    selection: $collection, values: MobileLibraryCollection.allCases,
                    accessibilityLabel: "Library collection", accessibilityID: "mobile_library_collection",
                    title: { $0.title(locale: locale) }, valueID: \.rawValue
                )
                .frame(maxWidth: 460)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
            }
    }
}

struct MobileWatchlistView: View {
    let state: MobileAppState
    let library: LibraryModel

    var body: some View {
        MobileLibraryCollectionView(
            state: state, library: library, collection: .watchlist,
            includesResume: true, includesWatched: true
        )
    }
}

struct MobileWatchedView: View {
    let state: MobileAppState
    let library: LibraryModel

    var body: some View {
        MobileLibraryCollectionView(state: state, library: library, collection: .watched, includesResume: false)
    }
}

private enum MobileLibraryCollection: String, CaseIterable, Hashable {
    case watchlist
    case watched

    func title(locale: Locale) -> String {
        MobileLocalization.string(self == .watchlist ? "Watchlist" : "Watched", locale: locale)
    }
    func emptyTitle(locale: Locale) -> String {
        MobileLocalization.string(self == .watchlist ? "Nothing saved yet" : "Nothing watched yet", locale: locale)
    }
    func emptyMessage(locale: Locale) -> String {
        MobileLocalization.string(self == .watchlist
            ? "Save a title from Home, Search, or its detail page and it will appear here."
            : "Titles you finish on any linked device will appear here.", locale: locale)
    }
    func searchPrompt(locale: Locale) -> String {
        MobileLocalization.string(self == .watchlist ? "Search your watchlist" : "Search watched titles",
                                  locale: locale)
    }
}

// The collection view keeps its render-key, bounded snapshot filtering, mutations and card actions together.
// swiftlint:disable:next type_body_length
private struct MobileLibraryCollectionView: View {
    let state: MobileAppState
    let library: LibraryModel
    let collection: MobileLibraryCollection
    let includesResume: Bool
    var includesWatched = false

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var query = ""
    @State private var filter = LibraryMediaFilter.all
    @State private var sort = LibrarySortOrder.recent
    private var episodeCollections: MobileEpisodeCollectionsModel { state.episodeCollections(for: library) }
    @State private var presentation = MobileLibraryPresentationModel()
    @State private var primaryLimit = 48
    @State private var resumeLimit = 24
    @State private var watchedLimit = 48
    @State private var pendingSeriesReset: LibraryRecord?
    @State private var presentationRefreshGate = MobilePresentationRefreshGate()
    @State private var mutationOutcome: MobileTitleMutationOutcome?
    @State private var mutationPresentation: LibraryModel.PresentationLease?

    private var context: MobileContentContext { MobileContentContext(state: state, library: library) }
    private var allowsDiscovery: Bool { state.allowsDiscovery }
    private var presentationIdentity: String { context.authority + "|" + collection.rawValue }
    private var snapshot: MobileLibraryPresentationSnapshot {
        _ = library.presentationRevision
        return presentation.snapshot(
            for: presentationIdentity, requestKey: presentationKey, buildKey: presentationBuildKey,
            permits: library.permitsPresentation
        )
    }
    private var presentationBuildKey: String {
        [context.authority, String(MobileEpisodeCollectionsModel.projectionRevision(library)),
         String(library.presentationPolicyRevision), String(episodeCollections.publicationRevision),
         collection.rawValue, query, filter.rawValue, sort.rawValue,
         String(includesResume), String(includesWatched)]
            .joined(separator: "|")
    }
    private var presentationKey: String {
        "\(presentationBuildKey)|authority=\(library.presentationRevision)"
    }
    private var presentationRequestKey: String {
        MobileLibraryPresentationModel.requestKey(
            buildKey: presentationBuildKey, restoreRevision: library.presentationRestoreRevision
        )
    }

    private var permittedEpisodeIDs: Set<MediaIdentifier>? {
        guard let collections = episodeCollections.collections else { return nil }
        // Presentation membership itself is intentionally ObservationIgnored; the revision read in
        // `presentationKey` schedules this rebuild, while these exact predicates filter its immutable input.
        let identifiers = Set(collections.continueWatching.map(\.id))
            .union(collections.watched.map(\.id))
            .union(collections.episodeContinue.map(\.id))
            .union(collections.episodeHistory.map(\.id))
            .union(collections.posterSeriesSizes.keys)
            .union(collections.markedSeries)
        return Set(identifiers.filter(library.permitsPresentation))
    }
    private var presentationWindowKey: String {
        "\(primaryLimit):\(resumeLimit):\(watchedLimit)"
    }
    private var hasEpisodeProjection: Bool {
        if state.isContinuingLocally { return state.localEpisodes != nil }
        return state.pairedLibrarySession?.episodes != nil
    }
    private var episodeProjectionReady: Bool {
        !hasEpisodeProjection || episodeCollections.collections != nil
    }
    private var cardWidth: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return horizontalSizeClass == .regular ? 260 : 220 }
        return horizontalSizeClass == .regular ? 170 : 142
    }
    private var inset: CGFloat { horizontalSizeClass == .regular ? 28 : 16 }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                // Continue is the episode projection's; the saved list below never waits for it.
                if includesResume, !episodeProjectionReady {
                    reservedContinueSection
                } else if includesResume, !snapshot.shownResume.isEmpty {
                    resumeSection
                }
                collectionContent
                if includesWatched, !snapshot.shownWatched.isEmpty { watchedContent }
            }
            .padding(.horizontal, inset)
            .padding(.vertical, 16)
        }
        .mobileScrollRestoration("vertical")
        .background(MobileTheme.background)
        .mobileScrollNamespace("library:\(context.authority):\(collection.rawValue)")
        .navigationTitle(collection.title(locale: locale))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: collection.searchPrompt(locale: locale))
        .toolbar { filterToolbar }
        .refreshable { await refresh() }
        .task(id: "\(episodeCollections.configurationKey(state: state, library: library))|"
            + "\(presentationActivity.allowsWork)") {
            guard presentationActivity.allowsWork else { return }
            await episodeCollections.refresh(state: state, library: library, context: context)
        }
        .task(id: "\(presentationRequestKey)|\(presentationActivity.allowsWork)") {
            let key = presentationKey
            let buildKey = presentationBuildKey
            let requestKey = presentationRequestKey
            let lane = "library-\(collection.rawValue)"
            guard presentationRefreshGate.admit(
                lane: lane, key: requestKey, activity: presentationActivity
            ) else {
                if !presentationActivity.allowsWork { presentation.suspend() }
                return
            }
            var didComplete = false
            defer {
                if !didComplete { presentationRefreshGate.abandon(lane: lane, key: requestKey) }
            }
            let published = await presentation.rebuild(
                key: key, buildKey: buildKey, identity: presentationIdentity,
                watchlist: library.watchlist, watched: library.watched,
                resume: library.continueWatching, episodeCollections: episodeCollections.collections,
                isWatchedCollection: collection == .watched, includesResume: includesResume,
                includesWatched: includesWatched, query: query, filter: filter, sort: sort,
                permittedEpisodeIDs: permittedEpisodeIDs
            )
            guard published, !Task.isCancelled, presentationActivity.allowsWork,
                  requestKey == presentationRequestKey else { return }
            presentationRefreshGate.complete(lane: lane, key: requestKey)
            didComplete = true
            if !snapshot.hasFilterChoices { filter = .all }
        }
        .task(id: presentationWindowKey) {
            presentation.setWindow(primary: primaryLimit, resume: resumeLimit, watched: watchedLimit)
        }
        .confirmationDialog(
            "Mark every episode unwatched?",
            isPresented: Binding(
                get: { pendingSeriesReset != nil },
                set: { if !$0 { pendingSeriesReset = nil } }
            )
        ) {
            Button("Unwatch All Episodes", role: .destructive) { performSeriesReset() }
            Button("Cancel", role: .cancel) { pendingSeriesReset = nil }
        } message: {
            Text("This clears episode progress for this profile on every linked Den device.")
        }
        .mobileTitleMutationAlert(mutationOutcome, locale: locale)
        .onChange(of: query) { _, _ in resetWindows() }
        .onChange(of: filter) { _, _ in resetWindows() }
        .onChange(of: sort) { _, _ in resetWindows() }
        .onChange(of: context.authority) { _, _ in
            resetWindows()
            retireMutation()
        }
        .onChange(of: collection) { _, _ in resetWindows() }
        .onChange(of: library.presentationRevision) { _, _ in
            presentation.cachePresentationFilter(
                for: presentationIdentity, requestKey: presentationKey, buildKey: presentationBuildKey,
                permits: library.permitsPresentation
            )
            guard let mutationPresentation,
                  !library.permitsPresentation(mutationPresentation) else { return }
            retireMutation()
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            guard !active else { return }
            presentationRefreshGate.suspend(
                lane: "library-\(collection.rawValue)", key: presentationRequestKey
            )
            presentation.suspend()
        }
        .onDisappear {
            presentationRefreshGate.suspend(
                lane: "library-\(collection.rawValue)", key: presentationRequestKey
            )
            presentation.suspend()
            retireMutation()
        }
        .accessibilityIdentifier("mobile_library_\(collection.rawValue)")
    }

    @ViewBuilder private var collectionContent: some View {
        if !presentation.isReady(for: presentationIdentity, buildKey: presentationBuildKey) {
            ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity, minHeight: 320)
        } else if snapshot.shown.isEmpty {
            if includesResume, !snapshot.shownResume.isEmpty {
                EmptyView()
            } else if snapshot.source.isEmpty, !includesResume || snapshot.resume.isEmpty {
                ContentUnavailableView(
                    collection.emptyTitle(locale: locale),
                    systemImage: collection == .watchlist ? "bookmark" : "checkmark.circle",
                    description: Text(collection.emptyMessage(locale: locale))
                )
                .frame(maxWidth: .infinity, minHeight: 320)
            } else {
                ContentUnavailableView.search(text: query.isEmpty ? filter.rawValue : query)
                    .frame(maxWidth: .infinity, minHeight: 260)
            }
        } else if collection == .watched, sort == .recent {
            ForEach(snapshot.shownGroups) { group in
                recordSection(group.title, records: group.records)
            }
        } else {
            recordSection(
                MobileLocalization.format("%@ · %lld", locale: locale,
                                          collection.title(locale: locale), Int64(snapshot.shownTotal)),
                records: snapshot.shown
            )
        }
        if snapshot.shown.count < snapshot.shownTotal { primaryPaginationSentinel }
    }

    private var resumeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeading("Continue Watching", count: snapshot.shownResume.count)
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    MobileWindowedLazyHStack(
                        snapshot.shownResume, id: { $0.id }, alignment: .top, spacing: 16
                    ) { record in
                        resumeCard(
                            record, progress: record.progress.value,
                            subtitle: continueSubtitle(record.id)
                        )
                    } placeholder: { _ in
                        MobilePosterGridPlaceholder().frame(width: cardWidth)
                    }
                    if snapshot.shownResume.count < snapshot.resumeTotal {
                        resumePaginationSentinel.frame(width: 1)
                    }
                }
                .padding(.vertical, 2)
            }
            .mobileScrollRestoration("rail:continue", initialEdge: .leading)
            .scrollIndicators(.hidden)
        }
        .accessibilityElement(children: .contain)
    }

    private var reservedContinueSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeading("Continue Watching", count: nil)
            HStack(spacing: 16) {
                ForEach(0..<3, id: \.self) { _ in
                    MobileArtworkSkeleton()
                        .frame(width: cardWidth, height: cardWidth * 1.5)
                        .clipShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
                }
            }
            .accessibilityHidden(true)
        }
    }

    private var watchedContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            sectionHeading("Watched", count: snapshot.watchedTotal)
            ForEach(snapshot.watchedGroups) { group in
                recordSection(group.title, records: group.records)
            }
            if snapshot.shownWatched.count < snapshot.watchedTotal { watchedPaginationSentinel }
        }
    }

    private var primaryPaginationSentinel: some View {
        pagingSentinel(id: "primary", limit: primaryLimit) { primaryLimit += 48 }
    }

    private var resumePaginationSentinel: some View {
        pagingSentinel(id: "resume", limit: resumeLimit) { resumeLimit += 24 }
    }

    private var watchedPaginationSentinel: some View {
        pagingSentinel(id: "watched", limit: watchedLimit) { watchedLimit += 48 }
    }

    private func pagingSentinel(id: String, limit: Int, advance: @escaping () -> Void) -> some View {
        Color.clear.frame(height: 1).task(id: "\(id):\(limit)") {
            let span = Perf.begin("mobile library scroll paging")
            advance()
            Perf.end(span, "\(id) from \(limit)")
        }.accessibilityHidden(true)
    }

    private func resetWindows() {
        primaryLimit = MobileLibraryPresentationModel.initialPrimaryLimit
        resumeLimit = MobileLibraryPresentationModel.initialResumeLimit
        watchedLimit = MobileLibraryPresentationModel.initialWatchedLimit
    }

    private func resumeCard(_ record: LibraryRecord, progress: Double?, subtitle: String?) -> some View {
        MobilePosterCard(
            state: state, library: library, item: record.displayItem,
            allowsDiscovery: allowsDiscovery, context: context, progress: progress,
            caption: subtitle, seriesSize: episodeCollections.collections?.posterSeriesSizes[record.id],
            width: cardWidth, menu: false
        )
        .overlay(alignment: .topTrailing) {
            if record.id.mediaType == .tv {
                Button { dismissFromContinueWatching(record) } label: {
                    Image(systemName: "xmark")
                        .font(.caption.bold())
                        .frame(width: 36, height: 30)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(mutationOutcome?.isSaving == true)
                .padding(6)
                .accessibilityLabel("Remove \(displayTitle(record)) from Continue Watching")
            }
        }
    }

    private func recordSection(_ title: String, records: [LibraryRecord]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeading(title, count: nil)
            MobileWindowedLazyVGrid(
                records, id: { $0.id }, columns: MobilePosterGridLayout.columns(horizontalSizeClass),
                alignment: .leading, spacing: 24
            ) { record in
                libraryCard(record)
            } placeholder: { _ in
                MobilePosterGridPlaceholder()
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func libraryCard(
        _ record: LibraryRecord,
        progress: Double? = nil,
        subtitle: String? = nil,
        offersActions: Bool = true
    ) -> some View {
        let card = MobilePosterCard(
            state: state, library: library, item: record.displayItem,
            allowsDiscovery: allowsDiscovery, context: context, progress: progress,
            caption: subtitle ?? historySubtitle(record.id),
            seriesSize: episodeCollections.collections?.posterSeriesSizes[record.id],
            width: nil, menu: false
        )
        if offersActions {
            card.overlay(alignment: .topTrailing) {
                Menu { cardActions(record) } label: {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.72), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(6)
                .accessibilityLabel("Actions for \(displayTitle(record))")
            }
            .contextMenu { cardActions(record) }
            .accessibilityActions {
                if isEpisodeHistory(record.id) {
                    Button("Unwatch all episodes") { pendingSeriesReset = record }
                } else if record.id.mediaType == .movie {
                    Button(collection == .watched ? "Mark unwatched" : "Mark watched") {
                        performStatusAction(record)
                    }
                }
                if library.isInWatchlist(record.id) {
                    Button("Remove from Watchlist") { performRemove(record) }
                }
            }
        } else {
            card
        }
    }

    @ViewBuilder private func cardActions(_ record: LibraryRecord) -> some View {
        if isEpisodeHistory(record.id) {
            Button(role: .destructive) { pendingSeriesReset = record } label: {
                Label("Unwatch All Episodes", systemImage: "arrow.uturn.backward.circle")
            }
            .disabled(mutationOutcome?.isSaving == true)
        } else if record.id.mediaType == .movie {
            Button { performStatusAction(record) } label: {
                Label(collection == .watched ? "Mark Unwatched" : "Mark Watched",
                      systemImage: collection == .watched ? "arrow.uturn.backward.circle" : "checkmark.circle")
            }
            .disabled(mutationOutcome?.isSaving == true)
        }
        // Taking a title off the watchlist leaves what was watched; un-seeing it is the action above.
        if library.isInWatchlist(record.id) {
            Button(role: .destructive) { performRemove(record) } label: {
                Label("Remove from Watchlist", systemImage: "trash")
            }
            .disabled(mutationOutcome?.isSaving == true)
        }
    }

    private func isEpisodeHistory(_ id: MediaIdentifier) -> Bool {
        episodeCollections.collections?.episodeHistory.contains { $0.id == id } == true
    }

    private func performSeriesReset() {
        guard let record = pendingSeriesReset else { return }
        pendingSeriesReset = nil
        perform(.seen, record: record) { presentation in
            if state.isContinuingLocally, state.localLibrary === library,
               let episodes = state.localEpisodes {
                let changed: Bool
                do { changed = try await episodes.unwatchAll(record.id) } catch { return false }
                guard context.isCurrent(in: state, library: library),
                      library.permitsPresentation(presentation),
                      state.localEpisodes === episodes else { return false }
                let remaining = await episodes.selections(for: record.id)
                guard changed || remaining.allSatisfy({ $0.progress <= 0 }) else { return false }
                guard await library.setWatched(
                    record.displayItem, watched: false, whilePresenting: presentation
                ) else { return false }
                await state.publishLocalEpisodeChanges(from: episodes)
                return context.isCurrent(in: state, library: library)
                    && library.permitsPresentation(presentation)
                    && !library.isWatched(record.id)
            } else if let session = state.pairedLibrarySession, session.library === library,
                      let episodes = session.episodes {
                return await session.unwatchSeries(
                    record.id, in: episodes, from: library, whilePresenting: presentation
                )
            }
            return false
        }
    }

    private func dismissFromContinueWatching(_ record: LibraryRecord) {
        perform(.continueWatching, record: record) { presentation in
            await MobileContinueWatching.dismiss(
                record.id, state: state, library: library, context: context,
                presentation: presentation
            )
        }
    }

    private func performStatusAction(_ record: LibraryRecord) {
        guard record.id.mediaType == .movie else { return }
        let watched = collection == .watchlist
        perform(.seen, record: record) { presentation in
            await library.setWatched(
                record.displayItem, watched: watched, whilePresenting: presentation
            )
        }
    }

    private func performRemove(_ record: LibraryRecord) {
        perform(.watchlist, record: record) { presentation in
            await library.setWatchlist(
                record.displayItem, listed: false, whilePresenting: presentation
            )
        }
    }

    private func perform(
        _ action: MobileTitleMutationAction, record: LibraryRecord,
        operation: @escaping @MainActor (LibraryModel.PresentationLease) async -> Bool
    ) {
        guard mutationOutcome?.isSaving != true,
              let presentation = library.presentationLease(for: record.id) else { return }
        let captured = context
        mutationPresentation = presentation
        let receipt = MobileTitleMutationOutcome.acquire(&mutationOutcome)
        receipt.perform(action: action, whileCurrent: {
            captured.isCurrent(in: state, library: library)
                && library.permitsPresentation(presentation, for: record.id)
        }, operation: { await operation(presentation) })
    }

    private func retireMutation() {
        mutationOutcome?.retire()
        mutationOutcome = nil
        mutationPresentation = nil
    }

    private func displayTitle(_ record: LibraryRecord) -> String {
        record.title.isEmpty ? "\(record.id.mediaType.displayName) #\(record.id.id.rawValue)" : record.title
    }

    private func continueSubtitle(_ id: MediaIdentifier) -> String? {
        episodeCollections.collections?.continueSubtitle(for: id)
    }

    private func historySubtitle(_ id: MediaIdentifier) -> String? {
        episodeCollections.collections?.historySubtitle(for: id)
    }

    private func refresh() async {
        let captured = context
        guard captured.isCurrent(in: state, library: library) else { return }
        if !state.isContinuingLocally, let session = state.pairedLibrarySession {
            await session.synchronize()
        } else {
            await library.refresh()
        }
    }

    private func sectionHeading(_ title: String, count: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(MobileLocalization.string(title, locale: locale)).font(.title3.bold())
            if let count { Text(count, format: .number).font(.subheadline).foregroundStyle(MobileTheme.muted) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ToolbarContentBuilder private var filterToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Picker("Type", selection: $filter) {
                    ForEach(LibraryMediaFilter.allCases, id: \.self) {
                        Text(MobileLocalization.string($0.rawValue, locale: locale)).tag($0)
                    }
                }
            } label: {
                Label("Filter", systemImage: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
            }
            .disabled(!snapshot.hasFilterChoices)
            .accessibilityIdentifier("mobile_library_filter")

            Menu {
                Picker("Sort", selection: $sort) {
                    ForEach(LibrarySortOrder.allCases, id: \.self) {
                        Text(MobileLocalization.string($0.rawValue, locale: locale)).tag($0)
                    }
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
            .accessibilityIdentifier("mobile_library_sort")
        }
    }
}
