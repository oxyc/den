import DenKit
import DenLibraryClient
import Observation
import SwiftUI
// swiftlint:disable file_length

/// Pure filter decisions for the Watchlist screen. Keeping these outside the view makes the conditional
/// filter deterministic rather than a focus-event side effect.
enum WatchlistLayout {
    static let pageSize = 24

    static func hasMixedTypes(_ items: [LibraryRecord]) -> Bool {
        LibraryMediaFilter.hasChoices(items)
    }

    static func normalisedFilter(_ filter: MediaTypeFilter,
                                 items: [LibraryRecord]) -> MediaTypeFilter {
        hasMixedTypes(items) ? filter : .all
    }

    /// The filter after the library changed under it (a card unmarked, a sync landing). It stays unless the
    /// collection stopped being mixed, and only then does the loaded depth go back to one page.
    static func afterLibraryChange(_ filter: MediaTypeFilter, paging: inout WatchlistPaging,
                                   items: [LibraryRecord]) -> MediaTypeFilter {
        let next = normalisedFilter(filter, items: items)
        if next != filter { paging.reset() }
        return next
    }

    /// The Watchlist billboard's titles: the watchlist most recently added first, as its rows order it, less any
    /// series with an episode seen, which Continue Watching already shows. Empty hides the billboard. Den Web's
    /// Watchlist billboard is the same list (den-edge `watchlistSlides`); neither asks atlas.
    static func billboard(_ watchlist: [LibraryRecord],
                          episodesSeen: (MediaIdentifier) -> Bool) -> [MediaItem] {
        watchlist.filter { $0.id.mediaType != .tv || !episodesSeen($0.id) }
            .sorted { $0.listedAt > $1.listedAt }
            .map(\.displayItem)
    }

    static func filtered(_ items: [LibraryRecord], by filter: MediaTypeFilter) -> [LibraryRecord] {
        let filter = normalisedFilter(filter, items: items)
        return items.filter { filter.includes($0.id.mediaType) }
    }

    /// The Watched titles by the month they were watched in, newest first, as the library orders them; a watch
    /// with no time (a bare flag from a tracker or an old import) goes under "Earlier", after every month.
    static func months(_ records: [LibraryRecord], calendar: Calendar = .current,
                       locale: Locale = .current) -> [WatchedMonth] {
        LibraryCollectionPresentation.watchedGroups(records, calendar: calendar, locale: locale)
            .map { WatchedMonth(id: $0.id, title: $0.title, records: $0.records) }
    }

    /// Where focus goes when `id` leaves Watched (unmarked or removed): the next card in its month, else the one
    /// before it, else the first card of the next month, else the last of the previous month. Without this a
    /// month whose only title went would take its grid, and focus, with it. nil when nothing else is shown.
    static func focusAfterRemoving(_ id: MediaIdentifier, from months: [WatchedMonth]) -> MediaIdentifier? {
        guard let monthIndex = months.firstIndex(where: { $0.records.contains { $0.id == id } }) else { return nil }
        let records = months[monthIndex].records.map(\.id)
        let index = records.firstIndex(of: id) ?? 0
        if index + 1 < records.count { return records[index + 1] }
        if index > 0 { return records[index - 1] }
        if monthIndex + 1 < months.count { return months[monthIndex + 1].records.first?.id }
        return monthIndex > 0 ? months[monthIndex - 1].records.last?.id : nil
    }

    /// Identity for one month's grid: a type-filter change is a deliberate switch that starts focus from the
    /// first card, while marking a title unwatched or paging further keeps it where it was.
    static func gridIdentity(filter: MediaTypeFilter, month: WatchedMonth) -> String {
        "\(filter.rawValue):\(month.id)"
    }

    /// "4 of 10 episodes" once the series' aired episodes are known; before that, only what was seen — a total
    /// would be a guess. nil when nothing was seen episode by episode (a series marked watched as a whole).
    static func progressText(seen: Int, aired: Int?) -> String? {
        guard seen > 0 else { return nil }
        if let aired, aired > 0 { return "\(seen) of \(aired) episodes" }
        return seen == 1 ? "1 episode" : "\(seen) episodes"
    }

    /// A Watched card's line: the series progress, then the day it was watched ("4 of 10 episodes · Mar 3").
    /// nil when neither is known, which leaves the card its year.
    static func watchedCaption(progress: String?, watchedAt: Date?, calendar: Calendar = .current,
                               locale: Locale = .current) -> PosterCaption? {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let day = watchedAt.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        let text = [progress, day?.formatted(style.month(.abbreviated).day())].compactMap { $0 }
        guard !text.isEmpty else { return nil }
        let spoken = [progress, day.map { "watched " + $0.formatted(style.month(.wide).day().year()) }]
        return PosterCaption(text: text.joined(separator: " · "), spoken: spoken.compactMap { $0 }.joined(separator: ", "))
    }
}

/// What the Watchlist draws, worked out with the Watched snapshot off the main thread (`WatchedProjector`), so
/// its `body` only reads finished values: the billboard, the saved rows, and Watched under each type filter.
struct WatchlistPresentation: Sendable, Equatable {
    let slides: [MediaItem]
    /// Identifies the billboard by its slides, so a watchlist change draws the new list.
    let billboardKey: String
    let savedMovies: [MediaItem]
    let savedSeries: [MediaItem]
    let hasMixedTypes: Bool
    /// Watched under each filter (`WatchlistLayout.filtered`) and by month (`WatchlistLayout.months`).
    private let filtered: [MediaTypeFilter: [LibraryRecord]]
    private let months: [MediaTypeFilter: [WatchedMonth]]
    /// Each Watched card's caption (`WatchlistLayout.watchedCaption`); absent when it has none.
    let captions: [MediaIdentifier: PosterCaption]

    init(watchlist: [LibraryRecord], collections: EpisodeLibraryCollections, startedSeries: Set<MediaIdentifier>) {
        slides = WatchlistLayout.billboard(watchlist) { startedSeries.contains($0) }
        billboardKey = Self.billboardKey(slides)
        savedMovies = Self.saved(watchlist, .movie)
        savedSeries = Self.saved(watchlist, .tv)
        let records = collections.watched
        hasMixedTypes = WatchlistLayout.hasMixedTypes(records)
        var filtered: [MediaTypeFilter: [LibraryRecord]] = [:]
        var months: [MediaTypeFilter: [WatchedMonth]] = [:]
        for filter in MediaTypeFilter.allCases {
            let shown = WatchlistLayout.filtered(records, by: filter)
            filtered[filter] = shown
            months[filter] = WatchlistLayout.months(shown)
        }
        self.filtered = filtered
        self.months = months
        var captions: [MediaIdentifier: PosterCaption] = [:]
        for record in records where captions[record.id] == nil {
            captions[record.id] = WatchlistLayout.watchedCaption(
                progress: record.id.mediaType == .tv ? collections.historySubtitle(for: record.id) : nil,
                watchedAt: record.watchedAt)
        }
        self.captions = captions
    }

    static func billboardKey(_ slides: [MediaItem]) -> String { "watchlist-\(slides.map(\.identifier).hashValue)" }

    /// The saved titles of one media type, as a poster row draws them.
    static func saved(_ watchlist: [LibraryRecord], _ type: MediaType) -> [MediaItem] {
        LibraryCollectionPresentation.saved(watchlist, type: type).map(\.displayItem)
    }

    func filtered(by filter: MediaTypeFilter) -> [LibraryRecord] { filtered[filter] ?? [] }

    /// The months of the first `count` titles under `filter`: `WatchlistLayout.months` of that prefix, which keeps
    /// Watched's own order, so it is the whole grouping cut off after `count` titles.
    func months(_ filter: MediaTypeFilter, first count: Int) -> [WatchedMonth] {
        var left = count
        var shown: [WatchedMonth] = []
        for month in months[filter] ?? [] {
            guard left > 0 else { break }
            var cut = month
            if cut.records.count > left { cut.records = Array(cut.records.prefix(left)) }
            left -= cut.records.count
            shown.append(cut)
        }
        return shown
    }
}

/// One month of the Watched grid.
struct WatchedMonth: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    var records: [LibraryRecord]
}

/// The Watchlist's copied Continue Watching row and the projection instance that supplied it. A profile replacement
/// creates another projection; until its own row lands, the new profile's last projection is used and an older async
/// answer is refused rather than briefly exposing the prior viewer's activity.
struct WatchlistContinueShelf: Equatable {
    private var authority: ObjectIdentifier?
    private var items: [ContinueItem]?

    @MainActor
    func visibleItems(in projection: WatchedProjection) -> [ContinueItem] {
        authority == ObjectIdentifier(projection) ? (items ?? projection.lastContinueItems())
                                                   : projection.lastContinueItems()
    }

    /// Returns true only when the current authority accepted a changed row.
    mutating func adopt(_ next: [ContinueItem], from source: WatchedProjection,
                        current: WatchedProjection) -> Bool {
        guard source === current else { return false }
        let nextAuthority = ObjectIdentifier(source)
        guard authority != nextAuthority || items != next else { return false }
        authority = nextAuthority
        items = next
        return true
    }
}

enum WatchlistMutationAction: Equatable {
    case watchlist, seen

    var failureMessageKey: String {
        switch self {
        case .watchlist: "Couldn’t update Watchlist. Your current state is still shown."
        case .seen: "Couldn’t update Seen. Your current state is still shown."
        }
    }

    var failureMessage: LocalizedStringKey { LocalizedStringKey(failureMessageKey) }
}

/// One receipt for the Watchlist route. A newer action, page replacement or disappearance retires the preceding
/// intent at the commit gate; a current storage refusal keeps its exact desired-state operation for one Retry.
@MainActor
@Observable
final class WatchlistMutationOutcome {
    struct Failure: Equatable {
        let id: Int
        let action: WatchlistMutationAction
    }

    private(set) var failure: Failure?
    private(set) var isSaving = false
    @ObservationIgnored private var mounted = false
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var retryOperation: Operation?
    @ObservationIgnored private var retryAuthority: (@MainActor () -> Bool)?

    typealias CommitGate = @MainActor () -> Bool
    typealias Operation = @MainActor (@escaping CommitGate) async -> Bool

    func mount() {
        guard !mounted else { return }
        mounted = true
        sequence &+= 1
    }

    func perform(action: WatchlistMutationAction,
                 whileCurrent: @escaping @MainActor () -> Bool,
                 operation: @escaping Operation) {
        start(action: action, whileCurrent: whileCurrent, operation: operation)
    }

    func retry() {
        guard !isSaving, let failed = failure,
              let operation = retryOperation, let authority = retryAuthority else { return }
        failure = nil
        retryOperation = nil
        retryAuthority = nil
        start(action: failed.action, whileCurrent: authority, operation: operation)
    }

    func dismissFailure() {
        guard !isSaving else { return }
        failure = nil
        retryOperation = nil
        retryAuthority = nil
    }

    /// Deterministic test seam; production observes `isSaving` and never waits on the receipt itself.
    func waitUntilSettled() async { await task?.value }

    func retire() {
        mounted = false
        sequence &+= 1
        task?.cancel()
        task = nil
        isSaving = false
        failure = nil
        retryOperation = nil
        retryAuthority = nil
    }

    private func start(action: WatchlistMutationAction,
                       whileCurrent: @escaping @MainActor () -> Bool,
                       operation: @escaping Operation) {
        sequence &+= 1
        let expected = sequence
        task?.cancel()
        failure = nil
        retryOperation = nil
        retryAuthority = nil
        guard mounted, whileCurrent() else { isSaving = false; return }
        isSaving = true
        task = Task { @MainActor [weak self] in
            let canCommit: CommitGate = { [weak self] in
                guard let self else { return false }
                return self.mounted && self.sequence == expected && whileCurrent()
            }
            let succeeded = await operation(canCommit)
            guard let self, expected == sequence, !Task.isCancelled else { return }
            task = nil
            isSaving = false
            guard canCommit() else { return }
            guard !succeeded else { return }
            failure = Failure(id: expected, action: action)
            retryOperation = operation
            retryAuthority = whileCurrent
        }
    }
}

/// Watchlist & Continue Watching (M4-05). Backed by the `LibraryStore`: Continue Watching, the saved
/// movies and the saved series as rows, then everything watched as a grid under a type filter.
/// In-progress items resume; long-press → Mark watched / Remove.
struct WatchlistView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.displayScale) private var displayScale
    /// nil until this view has asked for its own; until then the row as last projected is drawn.
    @State private var continueShelf = WatchlistContinueShelf()
    /// Follows only the semantic row revision, outside `body`; hidden and player-covered changes coalesce.
    @State private var continueGate = LibraryRevisionGate()
    @State private var paging = WatchlistPaging()
    @State private var watchedFilter: MediaTypeFilter = .all
    @State private var focusRestorationRequest: Int?
    @State private var focusRestorationTarget: MediaIdentifier?
    @State private var savedFocusRestoration = WatchlistSavedFocusRestoration()
    /// Where focus goes on the way back if the opened title has left Watched in the meantime.
    @State private var focusFallback: MediaIdentifier?
    @FocusState private var filterFocused: Bool
    /// Watched sits below the rows the tab opens on, and its month grids are the costliest thing the screen builds.
    /// It mounts in a task after the screen first shows (as Den Web mounts its lower shelves a task after the top
    /// one), so the frame that switches to the tab builds only what it shows; it then stays mounted.
    @State private var watchedMounted = false
    /// One route-level receipt, allocated once rather than one per card/menu.
    @State private var mutationOutcome = WatchlistMutationOutcome()

    var body: some View {
        // A bare discard is a ViewBuilder expression; keep this as a declaration so Observation tracks the read.
        // swiftlint:disable:next redundant_discardable_let
        let _ = app.library.presentationRevision
        // Projected off the main thread (`WatchedProjection`); nil only until the first projection lands, and the
        // billboard waits for it rather than show a started series it is about to drop.
        let watched = app.watchedProjection.watched
        let slides = (watched?.watchlist.slides ?? []).filter {
            app.library.permitsPresentation($0.identifier)
        }
        // Keyed by the slides, so a watchlist change draws the new list instead of the one the hero cached.
        let billboardKey = watched?.watchlist.billboardKey ?? WatchlistPresentation.billboardKey(slides)
        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            // The same trailer billboard Home opens with, over the household's own list. Kept OUT of the padded
            // stack so it bleeds full-width, as on Home.
            if !slides.isEmpty {
                FeaturedHero(images: app.images, load: { slides }, surfaceKey: billboardKey,
                             maxItems: slides.count, owned: true)
                    .equatable()
                    .id(billboardKey)
                    .task(id: billboardKey) {
                        app.releaseFeaturedSurfaces(prefix: "watchlist", keeping: billboardKey)
                    }
            }
            VStack(alignment: .leading, spacing: 36) {
                Text("Watchlist")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("watchlist_title")

                if !continueItems.isEmpty {
                    // The same list Home, Movies and Series show, built by the same function — the
                    // library's own `continueWatching` holds in-progress *records* only, so this
                    // screen used to miss every series whose progress lives in the episode store.
                    ContinueWatchingRow(items: continueItems,
                                        onDismiss: { _ in Task { await rebuildContinueItems() } })
                }

                savedRow("Watchlist · Movies", type: .movie, projected: watched?.watchlist.savedMovies)
                savedRow("Watchlist · Series", type: .tv, projected: watched?.watchlist.savedSeries)

                if let watched, !watched.records.isEmpty {
                    if watchedMounted { watchedSection(watched) }
                } else if watched != nil, app.library.watchlist.isEmpty, continueItems.isEmpty {
                    ContentUnavailableView {
                        Label("Nothing Saved Yet", systemImage: "bookmark")
                    } description: {
                        Text("Save titles and they’ll appear here.")
                    }
                    .frame(maxWidth: .infinity, minHeight: 260)
                    .accessibilityIdentifier("watchlist_empty_panel")
                }
            }
            .padding(.horizontal, 60)
            // Under a billboard, ride up over its lower third — the same overlap Home uses.
            .padding(.top, slides.isEmpty ? 40 : -300)
            .padding(.bottom, 40)
          }
        }
        .accessibilityIdentifier(AppTab.watchlist.accessibilityID)
        .alert("Couldn’t save change", isPresented: Binding(
            get: { mutationOutcome.failure != nil },
            set: { shown in if !shown { mutationOutcome.dismissFailure() } }
        )) {
            Button("Retry") { mutationOutcome.retry() }
                .accessibilityIdentifier("watchlist_mutation_retry")
            Button("Cancel", role: .cancel) { mutationOutcome.dismissFailure() }
        } message: {
            if let failure = mutationOutcome.failure { Text(failure.action.failureMessage) }
        }
        .countsRenders("WatchlistView")
        .task {
            // A task runs after the transaction that showed the tab has committed: a frame of its own.
            watchedMounted = true
            app.watchedProjection.start()
            await app.library.refresh()
            await rebuildContinueItems()
            // What the web or another TV changed since the last foreground: the watchlist is where it shows.
            await app.librarySync?.sync()
            await rebuildContinueItems()
            normaliseFilter()
        }
        .onAppear {
            mutationOutcome.mount()
            continueGate.follow(revision: { [app] in app.watchedProjection.continueRevision },
                                playerShown: { [router] in router.playRoute != nil },
                                refilter: { adoptProjectedContinueItems() })
            continueGate.appeared()
            // `appeared` deliberately clears hidden staleness because the caller's own refresh covers it.
            adoptProjectedContinueItems()
        }
        .onDisappear {
            continueGate.disappeared()
            mutationOutcome.retire()
        }
        .onChange(of: watched) { _, _ in normaliseFilter() }
        .onChange(of: router.watchlistPath.count) { oldCount, newCount in
            // Back from a title opened in Watched: its card, or its neighbour if it was unmarked meanwhile.
            if oldCount > 0, newCount == 0, let target = focusRestorationTarget {
                moveFocus(to: target, else: focusFallback)
            }
        }
    }

    /// The Watched months drawn so far.
    private var revealedMonths: [WatchedMonth] {
        app.watchedProjection.watched?.watchlist.months(watchedFilter, first: paging.visibleCount) ?? []
    }

    /// Put focus on `target` if Watched still shows it, else on `fallback`, else on the type filter, so a card
    /// leaving the grid never drops focus onto the tab bar (where Menu exits the app).
    private func moveFocus(to target: MediaIdentifier?, else fallback: MediaIdentifier?) {
        let shown = Set(revealedMonths.flatMap(\.records).map(\.id))
        guard let chosen = [target, fallback].compactMap({ $0 }).first(where: shown.contains) else {
            if WatchlistLayout.hasMixedTypes(watchedRecords) { filterFocused = true }
            return
        }
        focusRestorationTarget = chosen
        focusRestorationRequest = (focusRestorationRequest ?? 0) &+ 1
    }

    private var continueItems: [ContinueItem] {
        continueShelf.visibleItems(in: app.watchedProjection).filter {
            app.library.permitsPresentation($0.id)
        }
    }

    private func rebuildContinueItems() async {
        let projection = app.watchedProjection
        let items = await projection.continueItems()
        adoptContinueItems(items, from: projection)
    }

    /// A semantic projection revision has already built the row, so adopt it without asking the worker again.
    private func adoptProjectedContinueItems() {
        let projection = app.watchedProjection
        adoptContinueItems(projection.lastContinueItems(), from: projection)
    }

    private func adoptContinueItems(_ items: [ContinueItem], from projection: WatchedProjection) {
        var next = continueShelf
        guard next.adopt(items, from: projection, current: app.watchedProjection) else { return }
        // The same row again is not written, which would redraw the whole screen.
        continueShelf = next
    }

    /// The saved titles of one media type as a poster row; nothing at all when there are none. `projected` is the
    /// row as the projection worked it out; only before its first projection is it built here.
    @ViewBuilder private func savedRow(_ title: String, type: MediaType, projected: [MediaItem]?) -> some View {
        let items = (projected ?? WatchlistPresentation.saved(app.library.watchlist, type)).filter {
            app.library.permitsPresentation($0.identifier)
        }
        if !items.isEmpty {
            PosterRow(title: title, items: items, images: app.images, owned: true,
                      menu: { libraryMenu($0.identifier, source: .saved(type)) },
                      focusRestorationTarget: savedFocusRestoration.targets[type],
                      focusRestorationRequest: savedFocusRestoration.requests[type])
        }
    }

    private func watchedSection(_ watched: WatchedSnapshot) -> some View {
        let filtered = watched.watchlist.filtered(by: watchedFilter).filter {
            app.library.permitsPresentation($0.id)
        }
        return VStack(alignment: .leading, spacing: 24) {
            Text("Watched")
                .font(.title3.bold())
                .padding(.leading, 8)
                .accessibilityAddTraits(.isHeader)

            if watched.watchlist.hasMixedTypes {
                MediaTypeFilterPicker(selection: watchedFilterBinding,
                                      accessibilityID: "watchlist_type_filter", asTabs: true)
                    .focused($filterFocused)
            }

            if filtered.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Titles", systemImage: "checkmark.circle")
                } description: {
                    Text("Try another type.")
                }
                .frame(maxWidth: .infinity, minHeight: 260)
                .accessibilityIdentifier("watchlist_empty_panel")
            } else {
                watchedGrid(watched, filtered: filtered)
            }
        }
        // No identifier on this VStack. tvOS 27 pushes a container's accessibility identifier down onto
        // its descendants, which overwrote theirs: the type filter, the Watched heading and the grid all
        // came back as "library_section_Watched", so watchlist_type_filter could not be found at all.
        // Nothing ever looked this section up by name, so the identifier only did harm.
    }

    /// The revealed part of Watched, one grid per month under its own heading. Each grid is the same focus-
    /// remembering bridge as before; the focus engine moves between them geometrically.
    private func watchedGrid(_ watched: WatchedSnapshot, filtered: [LibraryRecord]) -> some View {
        let months = visibleMonths(watched, filtered: filtered)
        return LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(months) { month in
                Text(month.title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
                    .accessibilityAddTraits(.isHeader)
                monthGrid(month, isLast: month.id == months.last?.id, watched: watched, total: filtered.count)
            }
        }
    }

    private func monthGrid(_ month: WatchedMonth, isLast: Bool, watched: WatchedSnapshot,
                           total: Int) -> some View {
        // Windowing is paging for this local collection: the last grid asks for another page at the tail, and
        // unloaded off-screen cells stay cheap while the outer page (including the rows above) scrolls.
        FocusMemoryGrid(items: month.records.map(\.id),
                        itemWidth: 220, itemHeight: 426, sideInset: 28,
                        unloadOffscreen: true,
                        onReachEnd: isLast ? { paging.revealNext(total: total) } : nil,
                        prefetchURL: { id in
                            watched.byID[id].flatMap {
                                PosterCard.posterURL($0.displayItem, images: app.images, width: 220,
                                                     displayScale: displayScale)
                            }
                        },
                        accessibilityID: { $0.posterAccessibilityID },
                        accessibilityLabel: { id in
                            watched.byID[id].map {
                                PosterCard.voiceOverLabel($0.displayItem, caption: watched.watchlist.captions[id],
                                                          score: app.cardScore($0.displayItem))
                            } ?? ""
                        },
                        onSelect: {
                            guard app.library.permitsPresentation($0) else { return }
                            focusRestorationTarget = $0
                            focusFallback = WatchlistLayout.focusAfterRemoving($0, from: revealedMonths)
                            if let card = watched.byID[$0]?.displayItem { router.push(card) } else { router.push($0) }
                        },
                        content: { id, focused in
                            if let record = watched.byID[id] {
                                LibraryCard(item: record, caption: watched.watchlist.captions[id], focused: focused)
                                    .environment(app)
                            }
                        })
            .resettingFocus(when: WatchlistLayout.gridIdentity(filter: watchedFilter, month: month))
            // Only the grid holding the opened title restores focus to it on the way back.
            .restoringFocus(on: focusRestorationTarget.flatMap { target in
                month.records.contains { $0.id == target } ? target : nil
            }, when: focusRestorationRequest)
            .itemMenu { libraryMenu($0, source: .watched) }
            .accessibilityIdentifier("watchlist_grid_watched_\(month.id)")
    }

    private var watchedRecords: [LibraryRecord] {
        (app.watchedProjection.watched?.records ?? []).filter { app.library.permitsPresentation($0.id) }
    }

    private func visibleMonths(_ watched: WatchedSnapshot, filtered: [LibraryRecord]) -> [WatchedMonth] {
        let allowed = Set(filtered.map(\.id))
        var left = paging.visibleCount
        var shown: [WatchedMonth] = []
        for var month in watched.watchlist.months(watchedFilter, first: Int.max) {
            month.records.removeAll { !allowed.contains($0.id) }
            guard !month.records.isEmpty, left > 0 else { continue }
            if month.records.count > left { month.records = Array(month.records.prefix(left)) }
            left -= month.records.count
            shown.append(month)
        }
        return shown
    }

    private var watchedFilterBinding: Binding<MediaTypeFilter> {
        Binding(get: { watchedFilter }, set: { watchedFilter = $0; paging.reset() })
    }

    /// Writes only on a change: `paging` passed inout is a write to the state even when nothing moves, and each visit
    /// asks this.
    private func normaliseFilter() {
        var next = paging
        let filter = WatchlistLayout.afterLibraryChange(watchedFilter, paging: &next, items: watchedRecords)
        guard filter != watchedFilter else { return }
        paging = next
        watchedFilter = filter
    }

    // swiftlint:disable:next function_body_length
    private func libraryMenu(_ id: MediaIdentifier, source: WatchlistLayout.MenuSource) -> UIMenu? {
        let library = app.library
        let episodeProgress = app.episodeProgress
        guard let presentation = library.presentationLease(for: id),
              library.permitsPresentation(presentation),
              let item = WatchlistLayout.menuRecord(
                id, source: source, libraryRecord: library.record(id), watchedRecords: watchedRecords
              ) else { return nil }
        // Both actions take a Watched card out of its grid; focus goes to its neighbour once it has left.
        let leaving = item.status.value == .watched
        let neighbour = leaving ? WatchlistLayout.focusAfterRemoving(id, from: revealedMonths) : nil
        let savedNeighbour = WatchlistLayout.savedFocusTarget(
            afterRemoving: id, source: source,
            records: library.watchlist.filter { library.permitsPresentation($0.id) }
        )
        let statusAction: UIAction
        if leaving {
            statusAction = UIAction(title: "Mark Unwatched", image: UIImage(systemName: "arrow.uturn.backward")) { _ in
                performMutation(.seen, authority: .init(
                    library: library, episodes: episodeProgress, presentation: presentation
                )) { canCommit in
                    if item.id.mediaType == .tv {
                        return await SeriesWatchedCascade.markUnwatched(
                            item.displayItem, library: library, episodes: episodeProgress,
                            whilePresenting: presentation, canCommit: canCommit
                        )
                    } else {
                        return await library.setWatched(
                            item.displayItem, watched: false, whilePresenting: presentation,
                            canCommit: canCommit
                        )
                    }
                } onSuccess: {
                    moveFocus(to: nil, else: neighbour)
                }
            }
        } else {
            statusAction = UIAction(title: "Mark Watched", image: UIImage(systemName: "checkmark")) { _ in
                // A series cascades through every aired episode (AUD-02) — `app.library.markWatched`
                // alone would only write the title row, leaving the episode store disagreeing.
                performMutation(.seen, authority: .init(
                    library: library, episodes: episodeProgress, presentation: presentation
                )) { canCommit in
                    await SeriesWatchedCascade.markWatched(
                        item.id, library: library, episodes: episodeProgress,
                        whilePresenting: presentation, canCommit: canCommit
                    )
                } onSuccess: {
                    restoreSavedFocus(for: source, to: savedNeighbour)
                }
            }
        }
        // Taking a title off the watchlist leaves what was watched; un-seeing it is "Mark Unwatched".
        guard library.isInWatchlist(item.id) else { return UIMenu(children: [statusAction]) }
        let remove = UIAction(title: "Remove from Watchlist", image: UIImage(systemName: "trash"),
                              attributes: .destructive) { _ in
            performMutation(.watchlist, authority: .init(
                library: library, episodes: episodeProgress, presentation: presentation
            )) { canCommit in
                guard canCommit() else { return false }
                return await library.setWatchlist(
                    item.displayItem, listed: false, whilePresenting: presentation,
                    canCommit: canCommit
                )
            } onSuccess: {
                restoreSavedFocus(for: source, to: savedNeighbour)
            }
        }
        return UIMenu(children: [statusAction, remove])
    }

    private func performMutation(
        _ action: WatchlistMutationAction,
        authority: WatchlistMutationAuthority,
        operation: @escaping @MainActor (@escaping WatchlistMutationOutcome.CommitGate) async -> Bool,
        onSuccess: @escaping @MainActor () -> Void
    ) {
        mutationOutcome.perform(action: action, whileCurrent: {
            app.library === authority.library && app.episodeProgress === authority.episodes
                && authority.library.permitsPresentation(authority.presentation)
        }, operation: { canCommit in
            let succeeded = await operation(canCommit)
            if succeeded, canCommit() { onSuccess() }
            return succeeded
        })
    }

    private func restoreSavedFocus(for source: WatchlistLayout.MenuSource, to target: MediaIdentifier?) {
        savedFocusRestoration.restore(source: source, target: target)
    }
}

private struct WatchlistMutationAuthority {
    let library: LibraryModel
    let episodes: EpisodeProgressStore
    let presentation: LibraryModel.PresentationLease
}

private struct LibraryCard: View {
    let item: LibraryRecord
    let caption: PosterCaption?
    let focused: Bool
    @Environment(AppModel.self) private var app

    var body: some View {
        // The collection-view cell owns selection and its long-press menu; this view only draws the shared card.
        PosterCard(item: item.displayItem, images: app.images,
                   progress: item.status.value == .inProgress ? item.progress.value : nil,
                   caption: caption, staticFocus: focused)
            .countsRenders("WatchlistCell")
    }
}
