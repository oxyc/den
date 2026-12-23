import DenKit
import SwiftUI

/// A labelled, horizontally-scrolling carousel of posters (a Home/related row). Backed by
/// `FocusMemoryRow` (UICollectionView) so focus returns to the card you left after a detail
/// pop, and up/down re-entry lands on it — not the top-left card (V2-31).
///
/// Pass `loadMore` to make the row INFINITE: scrolling to the end pulls the next page and appends.
/// Omit it (default) for a plain fixed row — every existing caller keeps working unchanged.
///
/// Pass `initialLoader` (UX-09) to make the row load its OWN first page on appear — showing a skeleton
/// placeholder strip until items arrive, then paging on through the SAME loader — instead of the parent
/// pre-fetching every row before the tab can paint. An empty row hides; a failed row retains a compact Retry
/// without blanking its neighbours. Omit it (default nil) and the parent supplies `items` and `loadMore`.
struct PosterRow: View {
    private struct PageFailure: Equatable {
        let page: Int
        let message: String
    }

    let title: String
    var heading: ShelfHeading? = nil
    let items: [MediaItem]
    let images: TMDBImage
    /// Given the next page number (the initial `items` are page 1), returns that page's items; an empty
    /// result marks the row exhausted. nil = a fixed row.
    var loadMore: ((Int) async throws -> [MediaItem])?
    /// UX-09 self-loading seam: loads page `n` (page 1 = the initial strip). When set, the row fetches its
    /// own first page on appear (skeleton until it lands) and pages through this same closure; an empty first page
    /// hides the row, while a throw retains its reason and Retry. nil (default) = parent-supplied `items`.
    var initialLoader: ((Int) async throws -> [MediaItem])?
    /// A user-OWNED list (Watchlist / "My List") — rendered as-is, bypassing the discovery visibility
    /// gate (a title you saved must show even if you've since hidden its genre or marked it watched).
    /// Discovery rows leave this false, so filtering is the safe default: a new row is filtered unless
    /// it deliberately opts out here.
    var owned: Bool = false
    /// A plain genre shelf's resolved primary genre. TMDB's `with_genres` alone includes secondary matches.
    var primaryGenre: Int?
    /// A long-press menu per poster (the library's Mark watched / Remove); nil = none.
    var menu: ((MediaItem) -> UIMenu?)?
    /// A per-poster caption in place of the year line (see `PosterCard.caption`); nil = the year.
    var caption: ((MediaItem) -> PosterCaption?)?
    // An explicit recovery target after an owned row mutates under its focused card. The request changes only
    // after the mutation, so ordinary row updates retain the controller's existing focus memory at no extra cost.
    // Explicit defaults keep these source-compatible with every existing memberwise-initializer call.
    // swiftlint:disable:next implicit_optional_initialization
    var focusRestorationTarget: MediaIdentifier? = nil
    // swiftlint:disable:next implicit_optional_initialization
    var focusRestorationRequest: Int? = nil
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    @State private var selfItems: [MediaItem] = []
    @State private var selfResolved = false
    @State private var paged: [MediaItem] = []
    @State private var page = 1
    @State private var loading = false
    @State private var exhausted = false
    @State private var pageFailure: PageFailure?
    /// `shownItems` as last joined, so a re-render with the same pages hands the row the same array.
    @State private var joined = Derived<[[MediaItem]], [MediaItem]>()

    /// The page source: a self-loading row pages through its own `initialLoader`, a parent-fed row through `loadMore`.
    private var pager: ((Int) async throws -> [MediaItem])? { initialLoader ?? loadMore }
    /// Base first page: the row's own fetched page when self-loading, else the parent-supplied `items`.
    private var basePage: [MediaItem] { initialLoader == nil ? items : selfItems }
    /// Initial page plus everything paged in so far (raw — used for paging + dedup).
    private var rawItems: [MediaItem] { basePage + paged }
    /// What's actually shown. The discovery visibility gate is applied as items ENTER the row — parent-fed
    /// rows arrive pre-filtered from their model, self-loaded/paged items are gated in the load funcs — so
    /// `body` never calls `discoveryVisible`, and the row doesn't subscribe every grid to library+preferences
    /// (which re-rendered every visible row on any library write: progress ticks, watchlist toggles, reactions).
    private var shownItems: [MediaItem] { joined([basePage, paged]) { $0[0] + $0[1] } }

    /// Visibility plus semantic shelf membership. The corpus's label is authoritative where a card carries
    /// one or atlas has been asked about the title; anything else uses DenKit's genre-rarity fallback.
    private func admitted(_ items: [MediaItem]) -> [MediaItem] {
        let visible = owned ? items : app.discoveryVisible(items)
        guard let primaryGenre else { return visible }
        return visible.filter {
            IndexPrimaryGenre.matches($0, genreID: primaryGenre, labels: app.indexLabels)
        }
    }

    /// Parent-fed pages already passed the visibility gate; self-loaded pages still need the complete gate here.
    private func admittedPage(_ items: [MediaItem]) -> [MediaItem] {
        guard initialLoader == nil else { return admitted(items) }
        guard let primaryGenre else { return items }
        return items.filter { IndexPrimaryGenre.matches($0, genreID: primaryGenre, labels: app.indexLabels) }
    }

    var body: some View {
        Group {
            if initialLoader != nil, !selfResolved {
                skeletonRow.task { await loadFirstPage() }
            } else if initialLoader != nil, shownItems.isEmpty {
                if let pageFailure {
                    failedInitialRow(pageFailure)
                } else {
                    // An authoritative empty answer hides an optional self-loading row. A failure is kept above
                    // as a named, focusable retry so a provider outage cannot masquerade as an empty shelf.
                    EmptyView()
                }
            } else {
                loadedRow.countsRenders("PosterRow")
            }
        }
        .onChange(of: app.activeProfile.runtimeInstanceID) { _, _ in resetForProfileReplacement() }
    }

    private func resetForProfileReplacement() {
        selfItems = []
        selfResolved = false
        paged = []
        page = 1
        loading = false
        exhausted = false
        pageFailure = nil
    }

    /// The placeholder shown while a self-loading row fetches its first page — its header is up immediately
    /// (UX-09), with a strip of poster-shaped skeletons where the posters will land.
    private var skeletonRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            rowHeading
            HStack(spacing: 40) {
                ForEach(0..<6, id: \.self) { _ in PosterSkeleton(width: 220, height: 426) }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 426 + 56, alignment: .top)
        .accessibilityIdentifier("row_\(title)")
    }

    private var loadedRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            rowHeading
            FocusMemoryRow(items: shownItems, itemWidth: 220, itemHeight: 426,
                           onReachEnd: pager == nil ? nil : { Task { await loadNextPage() } },
                           prefetchURL: {
                               PosterCard.posterURL($0, images: images, width: 220, displayScale: displayScale)
                           },
                           // Rest on a poster → fetch its details into the HTTP cache, so its page opens
                           // from disk (or joins the request still in flight), and, after a longer rest, warm
                           // its trailer (the server prewarms the download) so the page's trailer starts fast.
                           // The row debounces this, runs it at utility priority, and cancels it when focus
                           // moves on (`FocusRest.warm`).
                           onFocusItem: { item in
                               let id = item.identifier
                               var trailer: (@MainActor @Sendable () async -> Void)?
                               if app.preferences.autoplayTrailers {
                                   trailer = { [app] in await app.prewarmTrailer(id) }
                               }
                               await FocusRest.warm(trailer: trailer, detail: { [app] in
                                   async let detail: Void = app.discovery.prefetchDetail(id)
                                   async let labels: Void = app.ensureLabels(for: [id])
                                   _ = await (detail, labels)
                               })
                           },
                           accessibilityID: { $0.identifier.posterAccessibilityID },
                           accessibilityLabel: {
                               PosterCard.voiceOverLabel($0, caption: caption?($0), score: app.cardScore($0))
                           },
                           onSelect: { router.push($0) },
                           content: { item, focused in
                PosterCard(item: item, images: images, caption: caption?(item), staticFocus: focused)
                    .environment(app)
            })
            .itemMenu { menu?($0) }
            // One card per title: the same title can arrive twice with different fields (two sources, a hydrated
            // copy), which compare unequal as whole items.
            .identified(by: \.identifier)
            .restoringFocus(on: focusRestorationTarget.flatMap { target in
                shownItems.first { $0.identifier == target }
            }, when: focusRestorationRequest)
            .frame(height: 426 + 56)
            .accessibilityIdentifier("row_\(title)")
            if let pageFailure {
                pageFailureButton(pageFailure)
            }
        }
    }

    private var rowHeading: some View {
        Text(heading?.localized(locale: locale) ?? title)
            .font(.title3.bold())
            .padding(.leading, 8)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("row_\(title)")
    }

    private func failedInitialRow(_ failure: PageFailure) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            rowHeading
            pageFailureButton(failure)
        }
    }

    private func pageFailureButton(_ failure: PageFailure) -> some View {
        let message = AppLocalization.string(failure.message, locale: locale)
        return Button { Task { await retryFailedPage(failure) } } label: {
            VStack(spacing: 8) {
                Label("Couldn’t load", systemImage: "wifi.exclamationmark").font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary)
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Retry").font(.callout.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(loading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(heading?.localized(locale: locale) ?? title). "
            + AppLocalization.string("Couldn’t load", locale: locale) + ". \(message) "
            + AppLocalization.string("Retry", locale: locale) + ".")
        .accessibilityIdentifier("row_\(title)_page_retry")
    }

    /// Load the row's own first page (UX-09 self-loading). An empty page resolves the row as absent; a throw
    /// preserves the exact page for Retry. Runs once — `selfResolved` gates the `.task`.
    private func loadFirstPage() async {
        guard let initialLoader, !selfResolved else { return }
        let fence = app.activeProfile.runtime.fence
        var accepted: [MediaItem] = []
        var seen: Set<MediaIdentifier> = []
        // Borrow the next page whenever a filter can empty this one, not only for a genre shelf.
        //
        // This was `primaryGenre == nil ? 1 : 3`, and `primaryGenre` is non-nil only for a `.discover`
        // category — so every subgenre and mood row got ONE attempt. A viewer with a release-year floor or
        // a hidden genre could have that single page filtered to nothing, and the row then rendered as
        // `EmptyView` with `exhausted` never set, so nothing would ever ask for page 2: a row backed by
        // hundreds of corpus titles vanished on the strength of its first twenty-four. atlas orders a row
        // confidence-then-votes, which front-loads exactly the older canonical titles a recency floor
        // removes, so it is the common case rather than a corner.
        let attempts = 3
        for sourcePage in 1...attempts {
            let raw: [MediaItem]
            do {
                raw = try await initialLoader(sourcePage)
            } catch is CancellationError {
                return
            } catch {
                guard fence.isCurrent else { return }
                pageFailure = PageFailure(page: sourcePage, message: DenErrorCopy.listPageMessage(for: error))
                selfItems = accepted
                selfResolved = true
                return
            }
            guard fence.isCurrent else { return }
            guard !raw.isEmpty else {
                exhausted = true
                break
            }
            page = sourcePage
            // Before filtering, not after: `admitted` reads the label snapshot, so a page whose labels are
            // not in it yet would draw and then visibly shrink when they arrived. A TMDB row needs this; an
            // atlas row's cards already carry their own primary genre and cost nothing here.
            await app.ensureLabels(for: raw.map(\.identifier))
            guard fence.isCurrent else { return }
            accepted.append(contentsOf: admitted(raw).filter { seen.insert($0.identifier).inserted })
            // A full visible strip is enough. A sparse or all-secondary page may borrow the next TMDB page,
            // just as the web shelf does, without allowing one empty filtered page to end the row.
            if accepted.count >= 8 { break }
        }
        guard fence.isCurrent else { return }
        selfItems = accepted
        selfResolved = true
    }

    /// Append the next page when the row is scrolled to its end (infinite scroll). One page per reach-end;
    /// an empty page ends the row and an error pauses it for Retry. Re-entrant calls are ignored.
    private func loadNextPage() async {
        guard let pager, !loading, !exhausted, pageFailure == nil else { return }
        let fence = app.activeProfile.runtime.fence
        loading = true
        defer { if fence.isCurrent { loading = false } }
        var requestedPage = page + 1
        do {
            // The same reason as `loadFirstPage`: any filter can empty a page, not only a genre shelf.
            let attempts = 3
            for _ in 0..<attempts {
                let next = page + 1
                requestedPage = next
                let raw = try await pager(next)
                guard fence.isCurrent else { return }
                guard !raw.isEmpty else { exhausted = true; return }
                page = next
                await app.ensureLabels(for: raw.map(\.identifier))
                guard fence.isCurrent else { return }
                // Parent-fed `loadMore` closures already apply visibility; primary-genre membership is still
                // local because TMDB cannot express it. Self-loading rows apply both here.
                let more = admittedPage(raw)
                var seen = Set(rawItems.map(\.identifier))
                let added = more.filter { seen.insert($0.identifier).inserted }
                if !added.isEmpty {
                    paged.append(contentsOf: added)
                    return
                }
                // A raw page with no admitted title is not EOF. Continue a bounded distance so broad secondary
                // genres cannot make a shelf disappear or stop early.
            }
            exhausted = true
        } catch is CancellationError {
            return
        } catch {
            guard fence.isCurrent else { return }
            pageFailure = PageFailure(page: requestedPage, message: DenErrorCopy.listPageMessage(for: error))
        }
    }

    /// Retry exactly the page that failed. The successful-page cursor advances only after an authoritative
    /// response, so a retry cannot skip a page or duplicate cards already retained on screen.
    private func retryFailedPage(_ failure: PageFailure) async {
        guard let pager, pageFailure == failure, !loading, !exhausted else { return }
        let fence = app.activeProfile.runtime.fence
        loading = true
        defer { if fence.isCurrent { loading = false } }
        do {
            let raw = try await pager(failure.page)
            guard fence.isCurrent, pageFailure == failure else { return }
            if raw.isEmpty {
                pageFailure = nil
                exhausted = true
                return
            }
            await app.ensureLabels(for: raw.map(\.identifier))
            guard fence.isCurrent else { return }
            let more = admittedPage(raw)
            var seen = Set(rawItems.map(\.identifier))
            let added = more.filter { seen.insert($0.identifier).inserted }
            page = failure.page
            pageFailure = nil
            if initialLoader != nil, failure.page == 1, selfItems.isEmpty {
                selfItems = added
                selfResolved = true
            } else {
                paged.append(contentsOf: added)
            }
            // A filtered page is not EOF. Resume the existing bounded pager once instead of requiring the
            // viewer to scroll an empty page or inventing an end-of-list verdict.
            if added.isEmpty {
                loading = false
                await loadNextPage()
            }
        } catch is CancellationError {
            return
        } catch {
            guard fence.isCurrent, pageFailure == failure else { return }
            pageFailure = PageFailure(page: failure.page, message: DenErrorCopy.listPageMessage(for: error))
        }
    }
}

extension AppModel {
    /// The single visibility gate for every DISCOVERY surface: hidden genres, hidden languages, hide-anime,
    /// missing-poster, and — unless `keepWatched` — hide-watched. This is the one
    /// implementation; `PosterRow` applies it by default and the row models filter through it too, so a
    /// title you've hidden can't leak into any discovery row. Owned lists (Watchlist / "My List") must NOT
    /// pass through this.
    func discoveryVisible(_ items: [MediaItem], keepWatched: Bool = false,
                          ignoringYearFloor: Bool = false) -> [MediaItem] {
        library.hidingWatched(preferences.visible(items, ignoringYearFloor: ignoringYearFloor),
                              when: !keepWatched && preferences.hideWatched)
    }

    /// Builds a `PosterRow.loadMore` from a paged fetch, running every page through `discoveryVisible` so
    /// appended pages match the first one.
    func pagedSource(hidingWatched: Bool = true,
                     _ fetch: @escaping (Int) async throws -> [MediaItem]) -> (Int) async throws -> [MediaItem] {
        { page in self.discoveryVisible(try await fetch(page), keepWatched: !hidingWatched) }
    }
}
