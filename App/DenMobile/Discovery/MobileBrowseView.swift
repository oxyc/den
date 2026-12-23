import DenKit
import DenLibraryClient
import Observation
import SwiftUI

#if DEBUG
struct MobileBrowseRetryTestRevisionKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var mobileBrowseRetryTestRevision: Int {
        get { self[MobileBrowseRetryTestRevisionKey.self] }
        set { self[MobileBrowseRetryTestRevisionKey.self] = newValue }
    }
}
#endif

enum MobileBrowseComposition {
    /// The tab's rows after its leading shelves, as tvOS builds them (`BrowseCatalog`): three taste-genre rows,
    /// then the category tail without those genres or a hidden one.
    nonisolated static func categories(
        mediaType: MediaType, records: [LibraryRecord], atlas: MobileAtlasContent,
        minimumYear: Int?, hiddenGenres: Set<Int> = [], excluding shelfIDs: Set<String>
    ) -> [DiscoveryCategory] {
        BrowseCatalog.genreRows(for: mediaType, records: records, hiddenGenres: hiddenGenres)
            + BrowseCatalog.tail(
                for: mediaType, records: records, hiddenGenres: hiddenGenres,
                subgenres: atlas.subgenres, moods: atlas.moods, minYear: minimumYear,
                currentYear: Calendar.current.component(.year, from: Date()), shownRowIDs: shelfIDs
            )
    }

    nonisolated static func revisionSignature(_ atlas: MobileAtlasContent) -> String {
        let featured = atlas.featured.map { String($0.hashValue) }.joined(separator: ",")
        let shelves = atlas.shelves.map { shelf in
            let arguments = shelf.heading.args.sorted { $0.key < $1.key }
                .map { $0.key + "=" + $0.value.text }.joined(separator: "&")
            return shelf.id + ":" + shelf.heading.id + ":" + arguments + ":" + shelf.heading.fallback + ":"
                + shelf.items.map { String($0.hashValue) }.joined(separator: ",")
        }.joined(separator: ";")
        return [featured, shelves, atlas.subgenres.joined(separator: ","), atlas.moods.joined(separator: ",")]
            .joined(separator: "|")
    }

    nonisolated static func stableLeadingShelves(
        core: [DiscoveryShelf], atlas: [DiscoveryShelf], coreSettled: Bool
    ) -> [DiscoveryShelf] {
        core + (coreSettled ? atlas : [])
    }

    nonisolated static func admittedRows(limit: Int, leading: Int, categories: Int) -> (leading: Int, categories: Int) {
        let admittedLeading = min(max(0, limit), leading)
        return (admittedLeading, min(max(0, limit - admittedLeading), categories))
    }
}

enum MobileBrowseFirstContent {
    enum Source: String, Equatable {
        case billboard, continueWatching, watchlist, discovery
    }

    nonisolated static func source(
        featured: Int, continueWatching: Int, watchlist: Int, discoveryRows: Int
    ) -> Source? {
        if featured > 0 { return .billboard }
        if continueWatching > 0 { return .continueWatching }
        if watchlist > 0 { return .watchlist }
        if discoveryRows > 0 { return .discovery }
        return nil
    }
}

struct MobileBrowseLifecycle: Equatable {
    private(set) var visibleRowCount = 2
    private(set) var didReportFirstContent = false
    private(set) var didReportSettled = false

    mutating func reset() { self = Self() }

    mutating func admitRows(total: Int, step: Int = 2) -> Bool {
        let next = min(total, visibleRowCount + step)
        guard next != visibleRowCount else { return false }
        visibleRowCount = next
        return true
    }

    mutating func reportFirstContent(_ source: MobileBrowseFirstContent.Source?) -> Bool {
        guard source != nil, !didReportFirstContent else { return false }
        didReportFirstContent = true
        return true
    }

    mutating func reportSettled() -> Bool {
        guard !didReportSettled else { return false }
        didReportSettled = true
        return true
    }
}

private struct MobileBrowseActivityKey<Value: Hashable>: Hashable {
    let value: Value
    let active: Bool
}

enum MobileBrowsePaging {
    nonisolated static func append(existing: [MediaItem], loaded: [MediaItem]) -> [MediaItem] {
        var seen = Set(existing.map(\.identifier))
        return existing + loaded.filter { seen.insert($0.identifier).inserted }
    }
}

enum MobileBrowseRetention {
    nonisolated static func requiresReset(loadedIdentity: String?, currentIdentity: String) -> Bool {
        loadedIdentity != currentIdentity
    }

    nonisolated static func shouldStart(settled: Bool, inFlight: Bool) -> Bool {
        !settled && !inFlight
    }
}

@MainActor
@Observable
final class MobileBrowsePageCoordinator {
    private(set) var items: [MediaItem] = []
    private(set) var page = 1
    private(set) var isLoading = false
    private(set) var finished = false
    private(set) var failure: MobileDiscoveryFailure?
    var canLoadMore: Bool { !finished && failure == nil }
    private var generation = 0
    @ObservationIgnored private var requestTask: Task<MobileMediaPageOutcome, Never>?

    func reset(load: @escaping @MainActor (Int) async -> [MediaItem]?) async {
        await reset { page -> MobileMediaPageOutcome in
            guard let items = await load(page) else { return .cancelled }
            return items.isEmpty ? .empty : .data(items)
        }
    }

    func reset(load: @escaping @MainActor (Int) async -> MobileMediaPageOutcome) async {
        generation &+= 1
        requestTask?.cancel()
        requestTask = nil
        items = []
        page = 1
        finished = false
        failure = nil
        isLoading = false
        await request(page: 1, generation: generation, load: load)
    }

    func next(load: @escaping @MainActor (Int) async -> MobileMediaPageOutcome) async {
        await request(page: page, generation: generation, load: load)
    }

    func next(load: @escaping @MainActor (Int) async -> [MediaItem]?) async {
        await next { page -> MobileMediaPageOutcome in
            guard let items = await load(page) else { return .cancelled }
            return items.isEmpty ? .empty : .data(items)
        }
    }

    func invalidate() {
        generation &+= 1
        requestTask?.cancel()
        requestTask = nil
        isLoading = false
    }

    private func request(
        page requestedPage: Int, generation expected: Int,
        load: @escaping @MainActor (Int) async -> MobileMediaPageOutcome
    ) async {
        guard expected == generation, !isLoading, !finished else { return }
        isLoading = true
        let span = Perf.begin("browse: category paging")
        let task = Task { await load(requestedPage) }
        requestTask = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard expected == generation, !Task.isCancelled else {
            Perf.discard(span)
            return
        }
        requestTask = nil
        isLoading = false
        switch outcome {
        case .cancelled:
            Perf.discard(span)
        case .failed(let reason):
            failure = reason
            Perf.end(span, "page \(requestedPage) retryable")
        case .empty:
            failure = nil
            page = requestedPage + 1
            finished = true
            Perf.end(span, "page \(requestedPage) exhausted")
        case .data(let loaded):
            failure = nil
            page = requestedPage + 1
            let merged = MobileBrowsePaging.append(existing: items, loaded: loaded)
            if merged != items { items = merged }
            Perf.end(span, "page \(requestedPage)")
        }
    }
}

private actor MobileBrowseDefinitionCache {
    static let shared = MobileBrowseDefinitionCache()
    private var values: [MobileBrowseDefinitionKey: [DiscoveryCategory]] = [:]
    private var order: [MobileBrowseDefinitionKey] = []

    func value(
        key: MobileBrowseDefinitionKey,
        build: @Sendable () -> [DiscoveryCategory]
    ) -> [DiscoveryCategory] {
        if let value = values[key] { return value }
        let value = build()
        values[key] = value
        order.append(key)
        if order.count > 16 {
            let evicted = order.removeFirst()
            values[evicted] = nil
        }
        return value
    }
}

@MainActor
@Observable
final class MobileBrowsePresentationModel {
    struct Snapshot: Equatable {
        let atlas: MobileAtlasContent
        let categories: [DiscoveryCategory]
        let atlasRevision: Int
        static let empty = Snapshot(atlas: MobileAtlasContent(), categories: [], atlasRevision: 0)
    }

    private(set) var snapshot = Snapshot.empty
    var atlas: MobileAtlasContent { snapshot.atlas }
    var categories: [DiscoveryCategory] { snapshot.categories }
    var atlasRevision: Int { snapshot.atlasRevision }
    private(set) var buildCount = 0
    private var appliedKey: MobileBrowseDefinitionKey?
    private var generation = 0
    private var pendingKey: MobileBrowseDefinitionKey?
    @ObservationIgnored private var buildTask: Task<[DiscoveryCategory], Never>?

    @discardableResult
    func rebuild(
        key: MobileBrowseDefinitionKey, input: MobileBrowsePresentationInput
    ) async -> Bool {
        if appliedKey == key { return true }
        let task: Task<[DiscoveryCategory], Never>
        let requestedGeneration: Int
        if pendingKey == key, let pending = buildTask {
            task = pending
            requestedGeneration = generation
        } else {
            generation &+= 1
            requestedGeneration = generation
            pendingKey = key
            buildTask?.cancel()
            task = Task {
                await MobileBrowseDefinitionCache.shared.value(key: key) {
                    MobileBrowseComposition.categories(
                        mediaType: input.mediaType, records: input.records, atlas: input.atlas,
                        minimumYear: input.minimumYear, hiddenGenres: input.hiddenGenres,
                        excluding: input.shelfIDs
                    )
                }
            }
            buildTask = task
        }
        let span = Perf.begin("mobile browse definitions")
        let loaded = await task.value
        Perf.end(span, "rows \(loaded.count)")
        await MobilePresentationWorkAudit.waitBeforePublication(
            surface: "browse-\(input.mediaType.rawValue)"
        )
        guard requestedGeneration == generation, pendingKey == key, !Task.isCancelled else {
            return appliedKey == key
        }
        buildCount &+= 1
        MobilePresentationWorkAudit.record(.derivedBuild, surface: "browse-\(input.mediaType.rawValue)")
        appliedKey = key
        pendingKey = nil
        buildTask = nil
        let revision = input.atlas == snapshot.atlas ? snapshot.atlasRevision : snapshot.atlasRevision &+ 1
        let next = Snapshot(atlas: input.atlas, categories: loaded, atlasRevision: revision)
        if next != snapshot { snapshot = next }
        return true
    }

    func reset() {
        generation &+= 1
        buildTask?.cancel()
        buildTask = nil
        pendingKey = nil
        appliedKey = nil
        if snapshot != .empty { snapshot = .empty }
    }

    func suspend() {
        generation &+= 1
        buildTask?.cancel()
        buildTask = nil
        pendingKey = nil
    }
}

struct MobileBrowsePresentationInput: Sendable {
    let mediaType: MediaType
    let records: [LibraryRecord]
    let atlas: MobileAtlasContent
    let minimumYear: Int?
    let shelfIDs: Set<String>
    var hiddenGenres: Set<Int> = []
}

/// What a Movies or Series record rail is drawn from: the rail's whole list, the episode collections, and the tab's
/// kind.
struct MobileBrowseRailSource: Equatable {
    let records: [LibraryRecord]
    let collections: EpisodeLibraryCollections?
    let mediaType: MediaType

    /// The rail's cells: this kind's records, a Continue Watching series captioned with its episode.
    func cells(continueWatching: Bool) -> [MobileRailCell] {
        let captions = Dictionary(
            (collections?.episodeContinue ?? []).map {
                ($0.id, "S\($0.target.episode.season) · E\($0.target.episode.episode)")
            },
            uniquingKeysWith: { first, _ in first }
        )
        return MobileRailCell.cells(
            records: records.filter { $0.id.mediaType == mediaType }, showsProgress: continueWatching,
            captions: captions, sizes: collections?.posterSeriesSizes ?? [:],
            resume: continueWatching ? collections?.resumeEpisodes ?? [:] : [:]
        )
    }
}

/// Movies and Series share Home and Apple TV's composition: local activity paints first, Atlas and the small TMDB
/// spine arrive independently, then the complete discovery catalog loads a row at a time.
struct MobileBrowseView: View {
    enum Kind: String {
        case movies = "Movies"
        case series = "Series"
        var mediaType: MediaType { self == .movies ? .movie : .tv }
    }

    let kind: Kind
    let state: MobileAppState
    let library: LibraryModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.mobilePresentationActivity) private var presentationActivity
#if DEBUG
    @Environment(\.mobileBrowseRetryTestRevision) private var retryTestRevision
#endif
    @State private var model = MobileHomeModel()
    private var episodeCollections: MobileEpisodeCollectionsModel { state.episodeCollections(for: library) }
    @State private var presentation = MobileBrowsePresentationModel()
    /// The picked services, resolved, which New Releases is scoped to.
    @State private var services = MobileHomeServicesModel()
    /// Web admits two discovery rows, then extends the window as the sentinel approaches the viewport.
    @State private var lifecycle = MobileBrowseLifecycle()
    @State private var settlement = MobileBrowseSettlement()
    @State private var windowIdentity: String?
    @State private var loadedIdentity: String?
    @State private var loadSettled = false
    @State private var loadInFlight = false
    @State private var loadGeneration: UInt64 = 0
    @State private var retryRevision = 0
    @State private var completedRetryRevision = 0
    @State private var coreSourceSettled = false
    @State private var firstContentSpan: Perf.Span?
    /// The record rails' cells, worked out again only when what they show changed.
    @State private var continueRail = Derived<MobileBrowseRailSource, [MobileRailCell]>()
    @State private var watchlistRail = Derived<MobileBrowseRailSource, [MobileRailCell]>()
    @State private var presentationRefreshGate = MobilePresentationRefreshGate()

    private var context: MobileContentContext { MobileContentContext(state: state, library: library) }
    private var allowsDiscovery: Bool {
        state.allowsDiscovery
    }
    private var cardWidth: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return horizontalSizeClass == .regular ? 250 : 210 }
        return horizontalSizeClass == .regular ? 170 : 142
    }
    private var inset: CGFloat { horizontalSizeClass == .regular ? 28 : 16 }
    private var savedPolicy: String {
#if DEBUG
        MobileProductionSmokeFixture.browseRetryPolicy() ?? ""
#else
        ""
#endif
    }
    private var continueWatching: [LibraryRecord] {
        (episodeCollections.collections?.continueWatching ?? library.continueWatching)
            .filter { $0.id.mediaType == kind.mediaType }
    }
    private var watchlist: [LibraryRecord] {
        library.watchlist.filter { $0.id.mediaType == kind.mediaType }
    }
    private var coreShelves: [DiscoveryShelf] {
        guard case .loaded(let shelves) = model.phase else { return [] }
        return shelves.compactMap(filteredShelf)
    }
    private var atlasShelves: [DiscoveryShelf] { presentation.atlas.shelves.compactMap(filteredShelf) }
    private var featured: [MediaItem] {
        let ranked = visibleDiscovery(presentation.atlas.featured.filter { $0.mediaType == kind.mediaType })
        if !ranked.isEmpty { return Array(ranked.prefix(40)) }
        return Array((atlasShelves.first?.items ?? coreShelves.first?.items ?? []).prefix(40))
    }
    private var browseCompositionKey: MobileBrowseDefinitionKey {
        MobileBrowseDefinitionKey(
            authority: context.authority, libraryIdentity: ObjectIdentifier(library), kind: kind.rawValue,
            contentRevision: library.contentRevision,
            minimumYear: state.pairedLibrarySession?.playbackPreferences?.minimumReleaseYear,
            shelfIDs: (coreShelves + atlasShelves).map(\.id), atlasRevision: presentation.atlasRevision,
            hiddenGenres: hiddenGenres.sorted()
        )
    }
    private var hiddenGenres: Set<Int> {
        Set(state.pairedLibrarySession?.playbackPreferences?.excludedGenreIDs ?? [])
    }
    /// Core's saved page can paint first. Append Atlas when it arrives so an async lane never inserts above and
    /// moves a row the viewer was already touching.
    private var leadingShelves: [DiscoveryShelf] {
        MobileBrowseComposition.stableLeadingShelves(
            core: coreShelves, atlas: atlasShelves, coreSettled: coreSourceSettled
        )
    }
    private var visibleLeadingShelves: ArraySlice<DiscoveryShelf> {
        leadingShelves.prefix(lifecycle.visibleRowCount)
    }
    private var visibleCategories: ArraySlice<DiscoveryCategory> {
        guard settlement.isSettled else { return [] }
        let allowance = max(0, lifecycle.visibleRowCount - leadingShelves.count)
        return presentation.categories.prefix(allowance)
    }
    private var discoveryRowCount: Int {
        leadingShelves.count + (settlement.isSettled ? presentation.categories.count : 0)
    }
    private var firstContentSource: MobileBrowseFirstContent.Source? {
        MobileBrowseFirstContent.source(
            featured: featured.count, continueWatching: continueWatching.count,
            watchlist: watchlist.count, discoveryRows: discoveryRowCount
        )
    }
    private var requestedRetryRevision: Int {
#if DEBUG
        max(retryRevision, retryTestRevision)
#else
        retryRevision
#endif
    }

    var body: some View {
        Group {
            if allowsDiscovery { browse } else {
                ContentUnavailableView(
                    "Browse unavailable for this profile",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("This profile can use its synced library and Continue Watching.")
                )
            }
        }
        .background(MobileTheme.background)
        .task(id: MobileBrowseActivityKey(value: context, active: presentationActivity.allowsWork)) {
            guard presentationActivity.allowsWork else { return }
            let identity = context.authority + ":" + kind.rawValue
            let requiresReset = MobileBrowseRetention.requiresReset(
                loadedIdentity: loadedIdentity, currentIdentity: identity
            )
            if !requiresReset, loadSettled {
                // TabView retains this route. Its task is cancelled while hidden, but the complete model, Atlas
                // rows and admitted window stay valid; returning must not throw them away and reshuffle the page.
                reportFirstContentIfNeeded(firstContentSource)
                return
            }
            if requiresReset {
                loadGeneration &+= 1
                loadInFlight = false
                loadedIdentity = identity
                loadSettled = false
                if let firstContentSpan { Perf.discard(firstContentSpan) }
                firstContentSpan = Perf.begin("browse: first content")
                settlement.reset()
                coreSourceSettled = false
                lifecycle.reset()
                windowIdentity = identity
                model.invalidate()
                model = MobileHomeModel()
                presentation.reset()
            }
            reportFirstContentIfNeeded(firstContentSource)
            _ = await runLoad(identity: identity)
        }
        .task(id: MobileBrowseActivityKey(value: requestedRetryRevision, active: presentationActivity.allowsWork)) {
            let revision = requestedRetryRevision
            guard revision > completedRetryRevision, presentationActivity.allowsWork else { return }
            let identity = context.authority + ":" + kind.rawValue
            guard await runLoad(identity: identity, force: true), requestedRetryRevision == revision else { return }
            completedRetryRevision = revision
        }
        .task(id: MobileBrowseActivityKey(
            value: episodeCollections.configurationKey(state: state, library: library),
            active: presentationActivity.allowsWork
        )) {
            guard presentationActivity.allowsWork else { return }
            await episodeCollections.refresh(state: state, library: library, context: context)
        }
        .task(id: MobileBrowseActivityKey(value: browseCompositionKey, active: presentationActivity.allowsWork)) {
            let key = browseCompositionKey
            let lane = "browse-\(kind.rawValue)"
            guard presentationRefreshGate.admit(
                lane: lane, key: key, activity: presentationActivity
            ) else { return }
            var didComplete = false
            defer {
                if !didComplete { presentationRefreshGate.abandon(lane: lane, key: key) }
            }
            let identity = context.authority + ":" + kind.rawValue
            if windowIdentity != identity {
                windowIdentity = identity
                lifecycle.reset()
            }
            guard await rebuildPresentation(), !Task.isCancelled, presentationActivity.allowsWork,
                  key == browseCompositionKey else { return }
            presentationRefreshGate.complete(lane: lane, key: key)
            didComplete = true
        }
        .refreshable {
            guard presentationActivity.allowsWork else { return }
            await state.refreshOnDemand()
            let identity = context.authority + ":" + kind.rawValue
            guard presentationActivity.allowsWork, !Task.isCancelled,
                  context.isCurrent(in: state, library: library) else { return }
            _ = await runLoad(identity: identity, force: true)
        }
        .onDisappear {
            presentationRefreshGate.suspend(
                lane: "browse-\(kind.rawValue)", key: browseCompositionKey
            )
            model.invalidate()
            loadGeneration &+= 1
            loadInFlight = false
            if let firstContentSpan { Perf.discard(firstContentSpan) }
            firstContentSpan = nil
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            guard !active else { return }
            presentationRefreshGate.suspend(
                lane: "browse-\(kind.rawValue)", key: browseCompositionKey
            )
            model.invalidate()
            presentation.suspend()
            loadGeneration &+= 1
            loadInFlight = false
        }
        .onChange(of: coreShelves.map(\.id)) { _, ids in
            if !ids.isEmpty { coreSourceSettled = true }
        }
        .onChange(of: firstContentSource, initial: true) { _, source in
            reportFirstContentIfNeeded(source)
        }
        .accessibilityIdentifier("mobile_browse_\(kind.rawValue.lowercased())")
    }

    private func reportFirstContentIfNeeded(_ source: MobileBrowseFirstContent.Source?) {
        guard let source, firstContentSpan != nil, lifecycle.reportFirstContent(source),
              let firstContentSpan else { return }
        Perf.end(firstContentSpan, "first \(source.rawValue)")
        self.firstContentSpan = nil
        PerformanceAudit.report(
            journey: .navigation, stage: .content,
            route: kind == .movies ? .movies : .series
        )
    }

    private var browse: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                if !featured.isEmpty {
                    MobileBrowseBillboard(
                        state: state, library: library, items: featured,
                        allowsDiscovery: allowsDiscovery, context: context
                    )
                }
                if !continueWatching.isEmpty {
                    recordRail(.fixed("shelf.continue_watching", "Continue Watching"),
                               records: episodeCollections.collections?.continueWatching ?? library.continueWatching,
                               continueWatching: true, derived: continueRail)
                }
                if !watchlist.isEmpty {
                    recordRail(.fixed("shelf.your_watchlist", "Your Watchlist"),
                               records: library.watchlist, continueWatching: false, derived: watchlistRail)
                }
                ForEach(visibleLeadingShelves) { shelf in shelfRail(shelf) }
                if case .loading = model.phase {
                    ForEach(0..<3, id: \.self) { _ in MobileBrowseShelfSkeleton(cardWidth: cardWidth) }
                } else if case .failed(let cause) = model.phase, atlasShelves.isEmpty {
                    failure(cause)
                }
                ForEach(visibleCategories) { category in
                    MobileBrowseCategoryRail(
                        category: category, state: state, library: library,
                        context: context, cardWidth: cardWidth
                    )
                }
                if lifecycle.visibleRowCount < discoveryRowCount {
                    Color.clear.frame(height: 1)
                        .task(id: lifecycle.visibleRowCount) {
                            let span = Perf.begin("browse: scroll row admission")
                            _ = lifecycle.admitRows(total: discoveryRowCount)
                            Perf.end(span, "through \(lifecycle.visibleRowCount)")
                        }
                        .accessibilityHidden(true)
                }
            }
            .padding(.bottom, 24)
        }
        .mobileScrollRestoration("vertical")
        .mobileScrollNamespace("browse:\(context.authority):\(kind.rawValue)")
    }

    /// `records` is the rail's whole list, of which this tab shows its own kind; the cells are worked out again only
    /// when it or the episode collections changed (`derived`).
    private func recordRail(_ title: MobileShelfTitle, records: [LibraryRecord], continueWatching: Bool,
                            derived: Derived<MobileBrowseRailSource, [MobileRailCell]>) -> some View {
        let source = MobileBrowseRailSource(records: records, collections: episodeCollections.collections,
                                            mediaType: kind.mediaType)
        return MobileMediaRail(
            title: title,
            cells: derived(source) { $0.cells(continueWatching: continueWatching) },
            state: state, library: library, allowsDiscovery: allowsDiscovery,
            context: context, cardWidth: cardWidth, continueWatching: continueWatching
        )
    }

    private func shelfRail(_ shelf: DiscoveryShelf) -> some View {
        MobileMediaRail(
            title: shelf.heading, items: shelf.items,
            state: state, library: library, allowsDiscovery: allowsDiscovery,
            context: context, cardWidth: cardWidth
        )
    }

    private func failure(_ cause: DenErrorCause) -> some View {
        ContentUnavailableView {
            Label("Couldn’t load \(kind.rawValue.lowercased())", systemImage: "wifi.exclamationmark")
        } description: {
            DenErrorCauseText(cause, note: "Your synced library is still available.")
        } actions: {
            Button("Try Again") { retryRevision = requestedRetryRevision &+ 1 }
                .buttonStyle(.denGlass)
                .disabled(loadInFlight)
                .accessibilityIdentifier("mobile_browse_retry")
#if DEBUG
                .accessibilityValue(String(completedRetryRevision))
#endif
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }

    private func filteredShelf(_ shelf: DiscoveryShelf) -> DiscoveryShelf? {
        let items = visibleDiscovery(shelf.items.filter { $0.mediaType == kind.mediaType })
        return items.isEmpty ? nil : DiscoveryShelf(
            id: "\(kind.rawValue.lowercased())-\(shelf.id)", heading: shelf.heading, items: items
        )
    }

    private func visibleDiscovery(_ items: [MediaItem]) -> [MediaItem] {
        PairedPlaybackPreferences.visibleDiscovery(
            items, preferences: state.pairedLibrarySession?.playbackPreferences, isWatched: library.isWatched
        )
    }

}

private extension MobileBrowseView {
    var allowsBrowseWork: Bool {
        presentationActivity.allowsWork && !Task.isCancelled
            && context.isCurrent(in: state, library: library)
    }

    func runLoad(identity: String, force: Bool = false) async -> Bool {
        guard allowsBrowseWork, loadedIdentity == identity,
              !loadInFlight, force || !loadSettled else { return false }
        loadGeneration &+= 1
        let generation = loadGeneration
        loadInFlight = true
        defer {
            if loadGeneration == generation { loadInFlight = false }
        }
        await load()
        guard loadGeneration == generation, loadedIdentity == identity, allowsBrowseWork else { return false }
        loadSettled = settlement.isSettled
        return true
    }

    func load() async {
        guard allowsBrowseWork else { return }
        let settled = Perf.begin("browse: settled")
        let policy = savedPolicy
        async let ranked = loadAtlas()
        // New Releases is scoped as on tvOS and Home: every pick in every country, with its tier variants.
        let preferences = state.pairedLibrarySession?.playbackPreferences
        let region = preferences?.watchRegion ?? Locale.current.region?.identifier ?? "US"
        let servicesAuthority = MobileHomeServicePresentation.authority(
            viewer: context.authority, libraryIdentity: ObjectIdentifier(library),
            region: region, picks: preferences?.servicePicks ?? []
        )
        await services.load(client: state.discoveryClient, preferences: preferences, authority: servicesAuthority)
        await model.load(
            client: state.discoveryClient, allowsDiscovery: allowsDiscovery,
            preferences: preferences,
            hidingWatchedWith: library, browseMediaType: kind.mediaType,
            saved: SavedShelfStore(
                profile: "mobile:" + context.authority,
                surface: kind == .movies ? .movies : .series,
                policy: policy, currentPolicy: { policy }
            ),
            providerIDs: services.isCurrent(authority: servicesAuthority) ? services.picked.providerIDs : []
        )
        let loadSurface = "browse-load-\(kind.mediaType.rawValue)"
        await MobilePresentationWorkAudit.waitBeforePublication(surface: loadSurface)
        guard allowsBrowseWork else {
            Perf.discard(settled)
            return
        }
        coreSourceSettled = true
        let loadedAtlas = await ranked ?? presentation.atlas
        guard allowsBrowseWork else {
            Perf.discard(settled)
            return
        }
        settlement.noteSourcesSettled()
        guard allowsBrowseWork else {
            Perf.discard(settled)
            return
        }
        guard await rebuildPresentation(atlas: loadedAtlas) else {
            Perf.discard(settled)
            return
        }
        guard allowsBrowseWork else {
            Perf.discard(settled)
            return
        }
        settlement.notePresentationSettled()
        finishLoad(settled)
    }

    func finishLoad(_ settled: Perf.Span) {
        let loadSurface = "browse-load-\(kind.mediaType.rawValue)"
        reportFirstContentIfNeeded(firstContentSource)
        if let firstContentSpan {
            Perf.end(firstContentSpan, "empty discovery")
            self.firstContentSpan = nil
        }
        MobilePresentationWorkAudit.record(.publish, surface: loadSurface)
        Perf.end(settled, kind.rawValue)
        if lifecycle.reportSettled() {
            PerformanceAudit.report(
                journey: .navigation, stage: .settled,
                route: kind == .movies ? .movies : .series
            )
        }
    }

    func rebuildPresentation(atlas: MobileAtlasContent? = nil) async -> Bool {
        guard allowsBrowseWork else { return false }
        let atlas = atlas ?? presentation.atlas
        let revision = atlas == presentation.atlas
            ? presentation.atlasRevision
            : presentation.atlasRevision &+ 1
        let key = MobileBrowseDefinitionKey(
            authority: context.authority, libraryIdentity: ObjectIdentifier(library), kind: kind.rawValue,
            contentRevision: library.contentRevision,
            minimumYear: state.pairedLibrarySession?.playbackPreferences?.minimumReleaseYear,
            shelfIDs: (coreShelves + atlas.shelves.compactMap(filteredShelf)).map(\.id),
            atlasRevision: revision, hiddenGenres: hiddenGenres.sorted()
        )
        let rebuilt = await presentation.rebuild(
            key: key,
            input: MobileBrowsePresentationInput(
                mediaType: kind.mediaType, records: library.allActiveRecords, atlas: atlas,
                minimumYear: state.pairedLibrarySession?.playbackPreferences?.minimumReleaseYear,
                shelfIDs: Set((coreShelves + atlas.shelves.compactMap(filteredShelf)).map(\.id)),
                hiddenGenres: hiddenGenres
            )
        )
        return rebuilt && allowsBrowseWork
    }

    func loadAtlas() async -> MobileAtlasContent? {
        await MobileBrowseAtlasLoader.load(
            state: state, library: library, kind: kind, context: context,
            activity: { presentationActivity }
        )
    }
}

private struct MobileBrowseCategoryRail: View {
    let category: DiscoveryCategory
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let cardWidth: CGFloat
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @Environment(\.locale) private var locale
    @State private var paging = MobileBrowsePageCoordinator()
    @State private var loadedIdentity: String?

    var body: some View {
        Group {
            if let failure = paging.failure, paging.items.isEmpty {
                pageFailure(failure)
            } else if paging.items.isEmpty, !paging.finished, paging.failure == nil {
                MobileBrowseShelfSkeleton(cardWidth: cardWidth)
            } else if !paging.items.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    MobileMediaRail(
                        title: category.heading, items: paging.items,
                        state: state, library: library, allowsDiscovery: true,
                        context: context, cardWidth: cardWidth,
                        loadMore: paging.canLoadMore ? { Task { await paging.next(load: loadPage) } } : nil
                    )
                    if let failure = paging.failure { pageFailure(failure) }
                }
            }
        }
        .task(id: MobileBrowseActivityKey(
            value: "\(context.authority):\(category.id)", active: presentationActivity.allowsWork
        )) {
            guard presentationActivity.allowsWork else {
                paging.invalidate()
                return
            }
            let identity = "\(context.authority):\(category.id)"
            if MobileBrowseRetention.requiresReset(
                loadedIdentity: loadedIdentity, currentIdentity: identity
            ) {
                loadedIdentity = identity
                await paging.reset(load: loadPage)
            } else if paging.items.isEmpty, !paging.finished {
                // A first page cancelled by tab departure resumes; a completed retained page stays untouched.
                await paging.next(load: loadPage)
            }
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { paging.invalidate() }
        }
        .onDisappear { paging.invalidate() }
    }

    private func loadPage(_ page: Int) async -> MobileMediaPageOutcome {
        guard presentationActivity.allowsWork,
              context.isCurrent(in: state, library: library) else { return .cancelled }
        let loaded = await state.discoveryCategory(category, page: page)
        guard presentationActivity.allowsWork,
              context.isCurrent(in: state, library: library), !Task.isCancelled else { return .cancelled }
        return loaded
    }

    private func pageFailure(_ failure: MobileDiscoveryFailure) -> some View {
        Button { Task { await paging.next(load: loadPage) } } label: {
            VStack(alignment: .leading, spacing: 6) {
                Label("Couldn’t load this row", systemImage: "wifi.exclamationmark")
                    .font(.headline)
                Text(verbatim: failure.localized(locale: locale)).font(.callout).foregroundStyle(.secondary)
                Text(verbatim: MobileLocalization.string(
                    paging.isLoading ? "Trying again…" : "Retry", locale: locale
                )).font(.callout.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(paging.isLoading)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(MobileLocalization.string("Couldn’t load this row", locale: locale)). "
                + "\(failure.localized(locale: locale)) \(MobileLocalization.string("Retry", locale: locale))."
        )
        .accessibilityIdentifier("mobile_browse_category_retry_\(category.id)")
    }
}

private struct MobileBrowseShelfSkeleton: View {
    let cardWidth: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RoundedRectangle(cornerRadius: 5).fill(.white.opacity(0.08)).frame(width: 210, height: 24)
            HStack(spacing: 14) {
                ForEach(0..<4, id: \.self) { _ in
                    MobileArtworkSkeleton().frame(width: cardWidth, height: cardWidth * 1.5)
                        .clipShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
                }
            }
        }
        .padding(.horizontal, 16)
        .accessibilityHidden(true)
    }
}

private struct MobileBrowseBillboard: View {
    let state: MobileAppState
    let library: LibraryModel
    let items: [MediaItem]
    let allowsDiscovery: Bool
    let context: MobileContentContext
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var selection = 0

    var body: some View {
        ZStack {
            ZStack {
                if items.indices.contains(selection) {
                    MobileBrowseBillboardBackdrop(
                        state: state, item: items[selection], active: presentationActivity.allowsWork
                    )
                        .id(items[selection].identifier)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.55), value: selection)
            LinearGradient(
                colors: [.clear, .black.opacity(0.3), MobileTheme.background],
                startPoint: .top, endPoint: .bottom
            )
            .allowsHitTesting(false)
            TabView(selection: $selection) {
                ForEach(Array(items.enumerated()), id: \.element.identifier) { index, item in
                    NavigationLink {
                        MobileDetailView(
                            state: state, library: library, item: item,
                            allowsDiscovery: allowsDiscovery, context: context
                        )
                        .mobilePresentationRoute()
                    } label: {
                        ZStack(alignment: .bottomLeading) {
                            Color.clear
                            VStack(alignment: .leading, spacing: 8) {
                                Text(item.title).font(sizeClass == .regular ? .largeTitle.bold() : .title.bold())
                                if !item.overview.isEmpty {
                                    Text(item.overview).font(.subheadline).lineLimit(2).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, sizeClass == .regular ? 28 : 16)
                            .padding(.bottom, 44)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
        }
        .frame(height: sizeClass == .regular ? 520 : 430)
        .overlay(alignment: .bottomLeading) {
            if items.count > 1 {
                HStack(spacing: 6) {
                    ForEach(0..<min(items.count, 9), id: \.self) { index in
                        Capsule().fill(index == selection ? .white : .gray.opacity(0.7))
                            .frame(width: index == selection ? 18 : 6, height: 6)
                    }
                }
                .padding(.leading, sizeClass == .regular ? 28 : 16)
                .padding(.bottom, 16)
            }
        }
    }
}

private struct MobileBrowseBillboardBackdrop: View {
    let state: MobileAppState
    let item: MediaItem
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var trailer: MobileTrailerCandidatePlayer?
    @State private var publicationFence = MobilePresentationPublicationFence()
    private let images = TMDBImage()

    var body: some View {
        ZStack {
            MobileArtwork(
                url: images.backdrop(item.backdropPath, .w1280) ?? images.poster(item.posterPath, .w500),
                title: item.title
            )
            if let trailer, !trailer.failed {
                MobileTrailerSurface(player: trailer.player)
                .allowsHitTesting(false)
            }
        }
        .task(id: MobileBrowseActivityKey(
            value: "\(item.identifier)-\(active)-\(reduceMotion)-"
                + "\(state.pairedLibrarySession?.playbackPreferences?.autoplayTrailers ?? true)",
            active: presentationActivity.allowsWork
        )) {
            let autoplay = state.pairedLibrarySession?.playbackPreferences?.autoplayTrailers ?? true
            guard presentationActivity.allowsWork else {
                publicationFence.invalidate()
                trailer?.suspend()
                return
            }
            guard active, !reduceMotion, autoplay else {
                publicationFence.invalidate()
                trailer?.suspend()
                return
            }
            if let trailer {
                trailer.play()
                return
            }
            guard let publication = publicationFence.begin(presentationActivity) else { return }
            MobilePresentationWorkAudit.record(.resolve, surface: "browse-\(item.mediaType.rawValue)")
            let answer = await state.trailer(for: item.identifier, tmdbKey: nil)
            guard publicationFence.accepts(publication, activity: presentationActivity), active, !reduceMotion,
                  state.pairedLibrarySession?.playbackPreferences?.autoplayTrailers ?? true else { return }
            if case .inline(let candidates) = answer, !candidates.isEmpty {
                let player = MobileTrailerCandidatePlayer(
                    candidates: candidates, repeats: true, auditSurface: "browse-\(item.mediaType.rawValue)"
                )
                trailer = player
                player.player.isMuted = true
                player.play()
            }
        }
        .onChange(of: trailer?.failed) { _, failed in
            guard failed == true else { return }
            trailer?.suspend()
            trailer = nil
        }
        .onDisappear {
            publicationFence.invalidate()
            trailer?.suspend()
        }
    }
}
