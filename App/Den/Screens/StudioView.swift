import DenKit
import SwiftUI

/// A push to one iconic studio's page, from a title's detail header. Carries the studio as atlas names it, so the
/// page has its title before anything loads.
struct StudioRoute: Hashable {
    let studio: AtlasStudio
}

/// One studio's titles, films and series together, in atlas's order (most voted first), paged for as long as
/// the studio has any.
@MainActor
@Observable
final class StudioModel {
    struct PageFailure: Equatable {
        let page: Int
        let message: String
    }

    var state: Loadable<[MediaItem]> = .loading
    private(set) var pageFailure: PageFailure?
    private(set) var isLoadingPage = false
    private let feed: AtlasFilterFeed
    private let admit: ([MediaItem]) -> [MediaItem]
    @ObservationIgnored private var nextPage = 1
    @ObservationIgnored private var exhausted = false
    @ObservationIgnored private var generation: UInt64 = 0

    init(studio: AtlasStudio, atlas: AtlasIndex?, admit: @escaping ([MediaItem]) -> [MediaItem]) {
        self.feed = AtlasFilterFeed(allTypes: [AtlasFilterItem("studio", studio.id)], atlas: atlas)
        self.admit = admit
    }

    /// The first page, or the next one. A page the visibility gate empties is skipped rather than taken for the
    /// end; an empty answer from atlas is the end.
    func loadMore() async {
        guard !isLoadingPage, !exhausted, pageFailure == nil else { return }
        await loadPage()
    }

    /// Retry the page that failed. `nextPage` advances only after an authoritative non-error answer, so this cannot
    /// skip a page or append a later page out of order.
    func retryFailedPage() async {
        guard pageFailure != nil, !isLoadingPage, !exhausted else { return }
        await loadPage()
    }

    private func loadPage() async {
        generation &+= 1
        let request = generation
        isLoadingPage = true
        var shown: [MediaItem] = []
        if case .loaded(let items) = state { shown = items }
        if shown.isEmpty, pageFailure != nil { state = .loading }
        defer {
            if generation == request { isLoadingPage = false }
        }
        var seen = Set(shown.map(\.identifier))
        while true {
            let requestedPage = nextPage
            let raw: [MediaItem]
            do {
                raw = try await feed.page(requestedPage)
            } catch is CancellationError {
                return
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                let message = DenErrorCopy.listPageMessage(for: error)
                DenLog.shared.warning(.addon, "studio page \(requestedPage) failed: \(error)")
                pageFailure = PageFailure(page: requestedPage, message: message)
                state = shown.isEmpty ? .failed(message) : .loaded(shown)
                return
            }
            guard generation == request, !Task.isCancelled else { return }
            guard !raw.isEmpty else {
                exhausted = true
                pageFailure = nil
                state = shown.isEmpty ? .empty : .loaded(shown)
                return
            }
            nextPage += 1
            let fresh = admit(raw).filter { seen.insert($0.identifier).inserted }
            if !fresh.isEmpty {
                shown += fresh
                pageFailure = nil
                state = .loaded(shown)
                return
            }
        }
    }

    /// A popped route may leave an HTTP implementation that cannot cancel immediately. It must not publish when
    /// that answer eventually arrives, and a retained loading flag must not block a later owner.
    func retire() {
        generation &+= 1
        isLoadingPage = false
    }
}

/// An iconic studio's page: its name over a poster grid of everything atlas credits to it.
struct StudioView: View {
    let route: StudioRoute
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.displayScale) private var displayScale
    @State private var model: StudioModel?
    @State private var pageTask: Task<Void, Never>?

    var body: some View {
        Group {
            if let model {
                LoadableView(state: model.state,
                             emptyMessage: "No titles from \(route.studio.name) to show.",
                             retry: { retry(model) },
                             content: { items in grid(items, model: model) })
            } else {
                LoadingView()
            }
        }
        .accessibilityIdentifier("studio_\(route.studio.id)")
        .task {
            if model == nil {
                let app = self.app
                let created = StudioModel(studio: route.studio, atlas: app.indexAccess.atlas,
                                          admit: { app.discoveryVisible($0) })
                model = created
                await created.loadMore()
            }
        }
        .onDisappear {
            pageTask?.cancel()
            model?.retire()
        }
    }

    private func grid(_ items: [MediaItem], model: StudioModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text(route.studio.name).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("studio_name")
                // The same focus-memory grid as a person's filmography, so a detail pop lands on the card left;
                // off-screen cards are emptied, as in Search, since a studio can run past a hundred titles.
                FocusMemoryGrid(items: items, itemWidth: 200, itemHeight: 396, unloadOffscreen: true,
                                onReachEnd: { loadMore(model) },
                                prefetchURL: {
                                    PosterCard.posterURL($0, images: app.images, width: 200,
                                                         displayScale: displayScale)
                                },
                                accessibilityID: { $0.identifier.posterAccessibilityID },
                                accessibilityLabel: { PosterCard.voiceOverLabel($0, score: app.cardScore($0)) },
                                onSelect: { router.push($0) },
                                content: { item, focused in
                    PosterCard(item: item, images: app.images, width: 200, staticFocus: focused)
                        .environment(app)
                })
                if let failure = model.pageFailure {
                    pageFailure(failure, model: model)
                }
            }
            .padding(.horizontal, 60)
            .padding(.vertical, 40)
        }
    }

    private func loadMore(_ model: StudioModel) {
        guard !model.isLoadingPage, model.pageFailure == nil else { return }
        pageTask = Task { await model.loadMore() }
    }

    private func retry(_ model: StudioModel) {
        guard !model.isLoadingPage, model.pageFailure != nil else { return }
        pageTask = Task { await model.retryFailedPage() }
    }

    private func pageFailure(_ failure: StudioModel.PageFailure, model: StudioModel) -> some View {
        Button { retry(model) } label: {
            VStack(spacing: 10) {
                Label("Couldn’t load", systemImage: "wifi.exclamationmark")
                    .font(.headline)
                Text(failure.message).font(.callout).foregroundStyle(.secondary)
                if model.isLoadingPage {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading")
                } else {
                    Text("Retry").font(.callout.weight(.semibold))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .disabled(model.isLoadingPage)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Couldn’t load. \(failure.message) Retry.")
        .accessibilityIdentifier("studio_page_retry")
    }
}
