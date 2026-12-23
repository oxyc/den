import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

struct MobileServiceAddonRail: View {
    let row: MobileServiceAddonRow
    let title: MobileShelfTitle
    let state: MobileAppState
    let library: LibraryModel
    let allowsDiscovery: Bool
    let context: MobileContentContext
    let cardWidth: CGFloat
    let country: String
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var items: [MediaItem]
    @State private var nextPage = 2
    @State private var loading = false
    @State private var reachedEnd: Bool
    @State private var pageTask: Task<Void, Never>?
    @State private var pageFence = MobileDetailPageFence()

    init(row: MobileServiceAddonRow, title: MobileShelfTitle, state: MobileAppState, library: LibraryModel,
         allowsDiscovery: Bool, context: MobileContentContext, cardWidth: CGFloat, country: String,
         initialItems: [MediaItem]) {
        self.row = row; self.title = title; self.state = state; self.library = library
        self.allowsDiscovery = allowsDiscovery; self.context = context; self.cardWidth = cardWidth
        self.country = country
        _items = State(initialValue: initialItems)
        _reachedEnd = State(initialValue: !row.canLoadMore || row.pageSize == 0)
    }

    var body: some View {
        MobileMediaRail(
            title: title, items: items, state: state, library: library,
            allowsDiscovery: allowsDiscovery, context: context, cardWidth: cardWidth,
            loadMore: nextPageAction
        )
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { invalidatePageRequest() }
        }
        .onDisappear { invalidatePageRequest() }
    }

    private var nextPageAction: (@MainActor () -> Void)? {
        reachedEnd ? nil : { @MainActor in requestNextPage() }
    }

    private func requestNextPage() {
        guard presentationActivity.allowsWork, pageTask == nil, !loading, !reachedEnd else { return }
        let token = pageFence.begin()
        pageTask = Task {
            await loadMore(token: token)
            guard pageFence.accepts(
                token, contextIsCurrent: context.isCurrent(in: state, library: library),
                cancelled: Task.isCancelled
            ) else { return }
            pageTask = nil
        }
    }

    private func loadMore(token: Int) async {
        guard presentationActivity.allowsWork, !loading, !reachedEnd,
              context.isCurrent(in: state, library: library) else { return }
        loading = true
        defer {
            if pageFence.accepts(
                token, contextIsCurrent: context.isCurrent(in: state, library: library),
                cancelled: false
            ) { loading = false }
        }
        let loaded = await state.serviceAddonRowPage(
            rowID: row.id, page: nextPage, pageSize: row.pageSize, country: country
        )
        guard presentationActivity.allowsWork, pageFence.accepts(
            token, contextIsCurrent: context.isCurrent(in: state, library: library),
            cancelled: Task.isCancelled
        ) else { return }
        nextPage += 1
        reachedEnd = loaded.isEmpty
        let existing = Set(items.map(\.identifier))
        items += visibleDiscovery(loaded).filter { !existing.contains($0.identifier) }
    }

    private func invalidatePageRequest() {
        pageTask?.cancel()
        pageTask = nil
        pageFence.invalidate()
        loading = false
    }

    private func visibleDiscovery(_ raw: [MediaItem]) -> [MediaItem] {
        PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, isWatched: library.isWatched
        )
    }
}

enum MobileServiceMediaFilter: String, CaseIterable, Hashable {
    case all = "All"
    case movies = "Movies"
    case series = "Series"

    func includes(_ type: MediaType) -> Bool {
        switch self {
        case .all: true
        case .movies: type == .movie
        case .series: type == .tv
        }
    }
}

enum MobileServiceChannelPresentation {
    static func heroCategory(
        _ categories: [DiscoveryCategory], filter: MobileServiceMediaFilter = .all
    ) -> DiscoveryCategory? {
        categories.first { filter.includes($0.mediaType) }
    }

    static func heroAddonItems(
        _ rows: [MobileServiceAddonRow], filter: MobileServiceMediaFilter,
        admit: ([MediaItem]) -> [MediaItem]
    ) -> [MediaItem] {
        for row in rows where filter.includes(row.mediaType) {
            let visible = admit(row.items)
            if !visible.isEmpty { return visible }
        }
        return []
    }

    static func categories(_ categories: [DiscoveryCategory], replacingWith addons: [MobileServiceAddonRow],
                           serviceID: Int) -> [DiscoveryCategory] {
        categories.filter { category in
            for type in [MediaType.movie, .tv] where addons.contains(where: { $0.mediaType == type }) {
                for sort in ServiceRowSort.allCases
                    where category.id == DiscoveryCatalog.serviceRowID(
                        serviceID: serviceID, mediaType: type, sort: sort
                    ) {
                    return !addons.contains {
                        $0.mediaType == type && sort.supersedes(addonRowTitle: $0.sourceTitle)
                    }
                }
            }
            return true
        }
    }

    static func addonTitle(_ row: MobileServiceAddonRow, type: MediaType,
                           namesType: Bool) -> MobileShelfTitle {
        guard let heading = row.heading, let base = serviceContextFallback(heading) else {
            // A missing/rejected heading remains the add-on's exact legacy name. Unknown semantic ids keep their
            // producer fallback verbatim instead of being reclassified from mutable English copy.
            return row.heading ?? .verbatim(row.sourceTitle)
        }
        var args = heading.args
        args["elides_service"] = "true"
        args["media_type"] = .string(type.rawValue)
        args["names_media_type"] = .string(namesType ? "true" : "false")
        let fallback = namesType ? "\(base) \(type == .movie ? "Movies" : "Series")" : base
        return ShelfHeading(id: heading.id, args: args, fallback: fallback)
    }

    private static func serviceContextFallback(_ heading: ShelfHeading) -> String? {
        switch heading.id {
        case "atlas.catalog.popular_on" where heading.args["service"]?.text.isEmpty == false: "Popular"
        case "atlas.catalog.new_on" where heading.args["service"]?.text.isEmpty == false: "New"
        case "atlas.catalog.coming_to" where heading.args["service"]?.text.isEmpty == false: "Coming"
        case "atlas.catalog.leaving_soon": "Leaving Soon"
        default: nil
        }
    }
}
