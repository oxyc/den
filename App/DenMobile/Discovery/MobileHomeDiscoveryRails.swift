import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

/// A curated Home shelf whose first page is delivered by the coalesced Home snapshot and whose tail is fetched
/// only when the viewer reaches it. This mirrors tvOS's `HomeView.pager(for:)`; without the pager, filtering a
/// twenty-item first page could leave three cards on iPhone with no way to reveal the remaining results.
struct MobileHomeCuratedRail: View {
    let shelf: DiscoveryShelf
    /// The service scope page one was asked under, which every later page keeps.
    let providerIDs: [Int]
    /// Each card's line where the row names one (Coming Soon); every other card shows its year.
    let captions: [MediaIdentifier: String]
    let state: MobileAppState
    let library: LibraryModel
    let allowsDiscovery: Bool
    let context: MobileContentContext
    let cardWidth: CGFloat
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @Environment(\.locale) private var locale
    @State private var items: [MediaItem]
    @State private var nextPage = 2
    @State private var loading = false
    @State private var reachedEnd = false
    @State private var pageFailure: MobileDiscoveryFailure?
    @State private var requestTask: Task<Void, Never>?
    @State private var requestFence = MobileDetailPageFence()

    init(shelf: DiscoveryShelf, providerIDs: [Int], captions: [MediaIdentifier: String] = [:],
         state: MobileAppState, library: LibraryModel, allowsDiscovery: Bool,
         context: MobileContentContext, cardWidth: CGFloat) {
        self.shelf = shelf; self.providerIDs = providerIDs; self.captions = captions
        self.state = state; self.library = library
        self.allowsDiscovery = allowsDiscovery; self.context = context; self.cardWidth = cardWidth
        _items = State(initialValue: shelf.items)
        _reachedEnd = State(initialValue: !Self.canPage(shelf.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MobileMediaRail(
                title: shelf.heading, items: items, state: state, library: library,
                allowsDiscovery: allowsDiscovery, context: context, cardWidth: cardWidth,
                loadMore: loadMoreAction, captions: captions
            )
            if let pageFailure { failureButton(pageFailure) }
        }
        .onChange(of: shelf.items) { _, fresh in replaceFirstPage(with: fresh) }
        .onChange(of: context) { _, _ in replaceFirstPage(with: shelf.items, replacingAuthority: true) }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { invalidateRequest() }
        }
        .onDisappear { invalidateRequest() }
    }

    private var loadMoreAction: (@MainActor () -> Void)? {
        reachedEnd || pageFailure != nil ? nil : { @MainActor in requestNextPage() }
    }

    private func replaceFirstPage(with fresh: [MediaItem], replacingAuthority: Bool = false) {
        guard replacingAuthority || fresh != items else { return }
        invalidateRequest()
        items = fresh
        nextPage = 2
        reachedEnd = !Self.canPage(shelf.id)
        pageFailure = nil
    }

    private static func canPage(_ id: String) -> Bool {
        HomeDiscoveryCatalog.homePageRequest(rowID: id) != nil
    }

    private func requestNextPage() {
        guard pageFailure == nil else { return }
        beginPageRequest()
    }

    private func retryFailedPage() {
        guard pageFailure != nil else { return }
        beginPageRequest()
    }

    private func beginPageRequest() {
        guard presentationActivity.allowsWork, requestTask == nil, !loading, !reachedEnd else { return }
        loading = true
        let token = requestFence.begin()
        requestTask = Task {
            // A watched/genre/year filter or overlap with page one can consume a whole raw page. Borrow a
            // bounded number of pages, as tvOS does, rather than stranding the rail at its old end sentinel.
            pageBurst: for _ in 0..<3 {
                let requestedPage = nextPage
                let outcome = await state.homeShelfPage(shelf.id, page: requestedPage, providerIDs: providerIDs)
                guard accepts(token) else { return }
                let raw: [MediaItem]
                switch outcome {
                case .cancelled:
                    break pageBurst
                case .failed(let failure):
                    pageFailure = failure
                    break pageBurst
                case .empty:
                    pageFailure = nil
                    reachedEnd = true
                    break pageBurst
                case .data(let loaded):
                    pageFailure = nil
                    raw = loaded
                }
                nextPage = requestedPage + 1
                let existing = Set(items.map(\.identifier))
                let fresh = visible(raw).filter { !existing.contains($0.identifier) }
                    .uniqued(by: \.identifier)
                if !fresh.isEmpty {
                    items.append(contentsOf: fresh)
                    break
                }
            }
            guard accepts(token) else { return }
            loading = false
            requestTask = nil
        }
    }

    private func failureButton(_ failure: MobileDiscoveryFailure) -> some View {
        Button(action: retryFailedPage) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Couldn’t load this row", systemImage: "wifi.exclamationmark").font(.headline)
                Text(verbatim: failure.localized(locale: locale)).font(.callout).foregroundStyle(.secondary)
                Text(verbatim: MobileLocalization.string(
                    loading ? "Trying again…" : "Retry", locale: locale
                )).font(.callout.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .buttonStyle(.bordered)
        .disabled(loading)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(MobileLocalization.string("Couldn’t load this row", locale: locale)). "
                + "\(failure.localized(locale: locale)) \(MobileLocalization.string("Retry", locale: locale))."
        )
        .accessibilityIdentifier("mobile_home_curated_retry_\(shelf.id)")
    }

    private func accepts(_ token: Int) -> Bool {
        presentationActivity.allowsWork && requestFence.accepts(
            token, contextIsCurrent: context.isCurrent(in: state, library: library),
            cancelled: Task.isCancelled
        )
    }

    private func visible(_ raw: [MediaItem]) -> [MediaItem] {
        PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, isWatched: library.isWatched
        )
    }

    private func invalidateRequest() {
        requestTask?.cancel()
        requestTask = nil
        requestFence.invalidate()
        loading = false
    }
}

extension MobileHomeCuratedRail: Equatable {
    /// A library revision rebuilds Home for owned/schedule sections. Keep an unchanged discovery-row owner alive:
    /// its request fence and paging state are local, while authority replacement still compares unequal below.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.shelf == rhs.shelf
            && lhs.providerIDs == rhs.providerIDs
            && lhs.captions == rhs.captions
            && lhs.state === rhs.state
            && lhs.library === rhs.library
            && lhs.allowsDiscovery == rhs.allowsDiscovery
            && lhs.context == rhs.context
            && lhs.cardWidth == rhs.cardWidth
    }
}

enum MobileRetainedPageLoad: Equatable {
    case reset, resume, keep

    static func action(loadedIdentity: String?, currentIdentity: String, settled: Bool) -> Self {
        if loadedIdentity != currentIdentity { return .reset }
        return settled ? .keep : .resume
    }
}

struct MobileDiscoveryCategoryRail: View {
    let category: DiscoveryCategory
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let cardWidth: CGFloat
    let hydrationScope: String?
    let showsLoadingPlaceholder: Bool
    let onFirstPageSettled: ((String) -> Void)?
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @Environment(\.locale) private var locale
    @State private var items: [MediaItem] = []
    @State private var page = 1
    @State private var reachedEnd = false
    @State private var pageFailure: MobileDiscoveryFailure?
    @State private var loading = false
    @State private var completedFirstLoad = false
    @State private var pageTask: Task<Void, Never>?
    @State private var pageFence = MobileDetailPageFence()
    @State private var loadedIdentity: String?
    @State private var firstPageSettled = false

    init(category: DiscoveryCategory, state: MobileAppState, library: LibraryModel,
         context: MobileContentContext, cardWidth: CGFloat, hydrationScope: String? = nil,
         showsLoadingPlaceholder: Bool = true,
         onFirstPageSettled: ((String) -> Void)? = nil) {
        self.category = category
        self.state = state
        self.library = library
        self.context = context
        self.cardWidth = cardWidth
        self.hydrationScope = hydrationScope
        self.showsLoadingPlaceholder = showsLoadingPlaceholder
        self.onFirstPageSettled = onFirstPageSettled
    }

    var body: some View {
        content
        .task(id: MobilePresentationTaskKey(
            value: "\(hydrationScope ?? context.authority):\(category.id)",
            active: presentationActivity.allowsWork
        )) {
            guard presentationActivity.allowsWork else {
                invalidatePageRequest()
                return
            }
            await loadFirstPage()
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { invalidatePageRequest() }
        }
        .onDisappear { invalidatePageRequest() }
    }

    @ViewBuilder
    private var content: some View {
        if let pageFailure, items.isEmpty {
            failureButton(pageFailure)
        } else if items.isEmpty, !completedFirstLoad {
            loadingPlaceholder
        } else if !items.isEmpty {
            populatedRail
        }
    }

    @ViewBuilder
    private var loadingPlaceholder: some View {
        if showsLoadingPlaceholder {
            MobileShelfSkeleton(cardWidth: cardWidth)
        } else {
            // Home admits deep categories lazily between already-settled rows. A category can need
            // several filtered pages and still resolve empty; reserving a complete anonymous shelf
            // during that probe creates a phantom row that later collapses. Keep a real task host with
            // no visible geometry, and insert the rail only when it has content.
            Color.clear.frame(height: 0).accessibilityHidden(true)
        }
    }

    private var populatedRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            MobileMediaRail(
                title: category.heading, items: items,
                state: state, library: library, allowsDiscovery: true,
                context: context, cardWidth: cardWidth,
                loadMore: loadMoreAction
            )
            if let pageFailure { failureButton(pageFailure) }
        }
    }

    private var loadMoreAction: (@MainActor () -> Void)? {
        pageFailure == nil ? { @MainActor in requestNextPage() } : nil
    }

    private func loadFirstPage() async {
        invalidatePageRequest()
        let identity = "\(hydrationScope ?? context.authority):\(category.id)"
        let action = MobileRetainedPageLoad.action(
            loadedIdentity: loadedIdentity, currentIdentity: identity, settled: firstPageSettled
        )
        if action == .reset {
            loadedIdentity = identity
            firstPageSettled = false
            items = []
            page = 1
            reachedEnd = false
            pageFailure = nil
            completedFirstLoad = false
        }
        guard action != .keep else {
            onFirstPageSettled?(category.id)
            return
        }
        let token = pageFence.begin()
        await loadNextPage(token: token)
        guard pageFence.accepts(
            token, contextIsCurrent: context.isCurrent(in: state, library: library),
            cancelled: Task.isCancelled
        ) else { return }
        firstPageSettled = completedFirstLoad
        if firstPageSettled { onFirstPageSettled?(category.id) }
    }

    private func requestNextPage() {
        guard pageTask == nil, !loading, !reachedEnd, pageFailure == nil else { return }
        let token = pageFence.begin()
        pageTask = Task {
            await loadNextPage(token: token)
            guard pageFence.accepts(
                token, contextIsCurrent: context.isCurrent(in: state, library: library),
                cancelled: Task.isCancelled
            ) else { return }
            pageTask = nil
        }
    }

    private func loadNextPage(token: Int) async {
        guard presentationActivity.allowsWork, !loading, !reachedEnd,
              context.isCurrent(in: state, library: library) else { return }
        loading = true
        let pageSpan = Perf.begin("home: category page burst")
        let startingPage = page
        let startingCount = items.count
        defer {
            Perf.end(
                pageSpan,
                "\(category.id): pages \(startingPage)..<\(page), +\(items.count - startingCount) card(s)"
            )
            if pageFence.accepts(
                token, contextIsCurrent: context.isCurrent(in: state, library: library),
                cancelled: false
            ) { loading = false }
        }
        var attempts = 0
        var nextItems = items
        // Match web's Pager.MAX_BURST: enough to fill a row after filtering without serially spending four
        // round-trips on one empty definition while the next rows wait behind it.
        while MobileHomeCategoryFill.needsAnotherPage(
            addedCount: nextItems.count - startingCount, attempts: attempts, reachedEnd: reachedEnd
        ) {
            let outcome = await state.discoveryCategory(
                category, page: page, hydrationScope: hydrationScope
            )
            guard presentationActivity.allowsWork, pageFence.accepts(
                    token, contextIsCurrent: context.isCurrent(in: state, library: library),
                    cancelled: Task.isCancelled
                  ) else { return }
            guard let loaded = loadedItems(from: outcome) else {
                // The burst deliberately publishes once, but a later physical page can fail after earlier pages
                // succeeded. Retain that authoritative prefix before exposing the exact failed-page retry.
                if pageFailure != nil, items != nextItems { items = nextItems }
                return
            }
            pageFailure = nil
            page += 1
            attempts += 1
            reachedEnd = loaded.isEmpty
            let existing = Set(nextItems.map(\.identifier))
            let fresh = visibleDiscovery(loaded).filter { !existing.contains($0.identifier) }
                .uniqued(by: \.identifier)
            nextItems += fresh
        }
        // A sparse category may consume three pages. Publish its complete first visible strip once instead of
        // rebuilding the Home graph after every page while the remaining pages are already in flight.
        if items != nextItems { items = nextItems }
        completedFirstLoad = true
    }

    private func loadedItems(from outcome: MobileMediaPageOutcome) -> [MediaItem]? {
        switch outcome {
        case .cancelled:
            return nil
        case .failed(let failure):
            pageFailure = failure
            completedFirstLoad = true
            return nil
        case .empty:
            return []
        case .data(let items):
            return items
        }
    }

    private func invalidatePageRequest() {
        pageTask?.cancel()
        pageTask = nil
        pageFence.invalidate()
        loading = false
    }

    private func retryFailedPage() {
        guard pageFailure != nil, pageTask == nil, !loading, !reachedEnd else { return }
        let token = pageFence.begin()
        pageTask = Task {
            await loadNextPage(token: token)
            guard pageFence.accepts(
                token, contextIsCurrent: context.isCurrent(in: state, library: library),
                cancelled: Task.isCancelled
            ) else { return }
            pageTask = nil
        }
    }

    private func failureButton(_ failure: MobileDiscoveryFailure) -> some View {
        Button(action: retryFailedPage) {
            VStack(alignment: .leading, spacing: 6) {
                Label("Couldn’t load this row", systemImage: "wifi.exclamationmark").font(.headline)
                Text(verbatim: failure.localized(locale: locale)).font(.callout).foregroundStyle(.secondary)
                Text(verbatim: MobileLocalization.string(
                    loading ? "Trying again…" : "Retry", locale: locale
                )).font(.callout.weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .buttonStyle(.bordered)
        .disabled(loading)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(MobileLocalization.string("Couldn’t load this row", locale: locale)). "
                + "\(failure.localized(locale: locale)) \(MobileLocalization.string("Retry", locale: locale))."
        )
        .accessibilityIdentifier("mobile_home_category_retry_\(category.id)")
    }

    private func visibleDiscovery(_ raw: [MediaItem]) -> [MediaItem] {
        PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, isWatched: library.isWatched
        )
    }
}

extension MobileDiscoveryCategoryRail: Equatable {
    /// As for curated rows, the request fence and paging state belong to this owner. Its settlement callback is
    /// scoped by `context`; a replacement authority compares unequal and installs its new callback.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.category == rhs.category
            && lhs.state === rhs.state
            && lhs.library === rhs.library
            && lhs.context == rhs.context
            && lhs.cardWidth == rhs.cardWidth
            && lhs.hydrationScope == rhs.hydrationScope
            && lhs.showsLoadingPlaceholder == rhs.showsLoadingPlaceholder
    }
}
