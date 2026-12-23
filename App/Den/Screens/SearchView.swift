import DenKit
import Nuke
import SwiftUI

/// Explore — browse-first search. Genre chips + a movie/series facet
/// before you type; native voice search over `/search/multi` once you do, facet-filtered.
struct SearchView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.displayScale) private var displayScale
    @State private var model: SearchModel?

    var body: some View {
        Group {
            if let model {
                SearchPage(model: model)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Loading")
            }
        }
        .accessibilityIdentifier(AppTab.search.accessibilityID)
        .countsRenders("SearchView")
        .task(id: app.activeProfile.runtimeAuthorityID) {
            model?.cancel()
            let created = SearchModel(discovery: app.discovery, preferences: app.preferences,
                                          reco: app.reco, library: app.library,
                                          index: { app.indexAccess },
                                          personalizationRecords: { app.discoveryRecords },
                                          approvedTitleIDs: {
                                              app.activeProfile.presentationResolver?
                                                  .explicitlyAuthorizedIdentifiers() ?? []
                                          },
                                          resolveApprovedTitle: { id in
                                              await app.activeProfile.presentationResolver?.resolveItem(id)
                                          })
                let scale = displayScale
                created.warmPosters = { items in
                    await withTaskGroup(of: Void.self) { group in
                        let urls = items.compactMap {
                            PosterCard.posterURL($0, images: app.images, width: 200, displayScale: scale)
                        }
                        for url in urls {
                            // Below UI priority: prewarming the personalized feed's posters must not fight the
                            // decodes for the cards the user is actively scrolling through. Resize to the exact
                            // card width so the memory-cache key matches `PosterImage`.
                            let request = ImageRequest(url: url, processors: [ImageProcessors.Resize(width: 200)])
                            group.addTask(priority: .utility) { _ = try? await ImagePipeline.shared.image(for: request) }
                        }
                    }
                }
            model = created
            if let pending = router.pendingSearch {
                router.pendingSearch = nil
                model?.query = pending
                model?.submitSearch()
            } else if model?.isBrowsing == false, model?.isSearchingText == false {
                await model?.exploreSuggestions()   // arrive on the "Your Suggestions" feed, not a blank screen
            }
        }
        .onChange(of: app.library.presentationRevision) { _, _ in
            model?.presentationAuthorityChanged(app.library.lastPresentationChange)
        }
    }
}

/// The search field and the page under it. Its own view because `.searchable` reads the query here, so this redraws
/// on every keystroke — and must hold nothing else: the rail and results below are equatable and redraw only when
/// what they read from the model changes.
private struct SearchPage: View {
    @Bindable var model: SearchModel
    /// Tracks the focused rail filter so returning to the rail (Left from the grid) lands on the ACTIVE
    /// filter, not the geometrically-nearest one.
    @FocusState private var focusedRail: String?

    var body: some View {
        // One scrolling page with `.searchable` on the ScrollView: the native search field is full-width at the
        // top of the scroll content and scrolls up out of view as you scroll into the results. Sidebar (left) +
        // the LazyVGrid results (right) scroll with it. (`.searchable` needs ~full width, so it must span the
        // whole top — a narrow right column clips it.)
        ScrollView {
            HStack(alignment: .top, spacing: 0) {
                // `.equatable()`: a focus binding never compares equal, so without it every keystroke that
                // re-evaluates this page re-ran both columns. What they read from the model still updates them.
                SearchRail(model: model, focusedRail: $focusedRail).equatable()
                SearchResultsColumn(model: model, focusedRail: $focusedRail).equatable()
            }
        }
        .scrollIndicators(.hidden)
        .searchable(text: $model.query, prompt: model.destination == .people ? "Search people" : "Movies, series")
        // The model starts searches from `query` itself (its `didSet`).
        .onSubmit(of: .search) { model.submitSearch() }
        .onExitCommand(perform: model.exitReturnsToSuggestions ? { model.clearExplore() } : nil)
        .releasesKeyboardOnDisappear()
        .sheet(isPresented: $model.presentsFilters) { SearchFilterPanel(model: model) }
        .countsRenders("SearchField")
    }
}

/// The filtered results — a vertical focus-memory grid (V2-31) content-sized so it scrolls with the page
/// (letting the search field scroll away), while the `UICollectionView` bridge remembers the last-focused
/// card and restores it on a navigation pop (return-to-top) — which the previous `LazyVGrid` could not
/// (it de-realized the focused cell on a fast scroll, jumping focus to the rail). Pages in more as the tail
/// cards appear (infinite scroll); selection runs through `Router.push` (a cell can't host a NavigationLink).
///
/// Its own view, like `SearchRail`, so it re-renders when the results change and not on every keystroke: the
/// page above re-evaluates whenever the search field's text does, because `.searchable` reads it there.
private struct SearchResultsColumn: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model }

    let model: SearchModel
    @FocusState.Binding var focusedRail: String?
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    /// Cap on cards the content-sized grid holds. Off-screen cards are emptied to a bare box (`unloadOffscreen`)
    /// so only a screenful is ever "real" — but every item is still a live cell, so bound the count rather than
    /// letting it grow to TMDB's 10k (which would be 10k empty cells). Well past what anyone hand-scrolls.
    private static let maxItems = 2000
    /// The grid's items as last sliced from the results, so a re-render with the same results hands the grid the
    /// same array (and slices nothing), and a page appended to them slices only that page.
    @State private var sliced = SearchResultsSlice()

    var body: some View {
        Group {
            if case .loaded(let results) = model.state {
                let generation = model.resultsGeneration
                let media = slice(results, generation: generation)
                // Content-sized (so the search field still scrolls away with the page), but off-screen cards
                // are emptied via `unloadOffscreen` — so the whole loaded feed can be shown and paged to the
                // cap while only the on-screen screenful pays for images/`.task`. Pages the source at the tail.
                VStack(spacing: 24) {
                    if model.destination == .titles, !model.selectedFacets.isEmpty {
                        SearchSelectedFacets(model: model)
                    }
                    FocusMemoryGrid(items: media.shown, itemWidth: 200,
                                    itemHeight: model.destination == .people ? 290 : 396,
                                    unloadOffscreen: true,
                                    onReachEnd: {
                                        if model.destination == .titles, media.resultCount < Self.maxItems {
                                            Task { await model.loadMoreGenre() }
                                        }
                                    },
                                    prefetchURL: { posterURL(for: $0) },
                                    // Left from the first column goes back to the ACTIVE category even once the
                                    // page has scrolled the rail out of vertical reach, where the focus engine
                                    // alone finds nothing to the left.
                                    onLeadingEscape: { focusedRail = SearchRail.activeRailID(model) },
                                    accessibilityID: { accessibilityID(for: $0) },
                                    accessibilityLabel: { voiceOverLabel(for: $0) },
                                    onSelect: { select($0) },
                                    content: { result, focused in resultCard(result, focused: focused) })
                        .growing(as: generation)
                        .accessibilityIdentifier("search_results")
                    if let failure = model.pageFailure {
                        pageFailure(failure)
                    }
                }
            } else if case .loading = model.state {
                // Skeleton poster grid while the feed loads — same layout as the real grid, so the page reads
                // as "content loading" (shell + sidebar already up) instead of a blank spinner, and nothing
                // jumps when posters land.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 200), spacing: 40)], spacing: 40) {
                    ForEach(0..<15, id: \.self) { _ in
                        PosterSkeleton(width: 200, height: 300)
                    }
                }
                .padding(40)
                .accessibilityHidden(true)
            } else {
                // Empty / error fill ONE viewport (not the infinite scroll height — that ballooned the
                // maxHeight:.infinity retry card off-screen).
                LoadableView(
                    state: model.state,
                    emptyMessage: emptyMessage,
                    emptyActionLabel: emptyActionLabel,
                    emptyAction: model.needsKey || model.peopleUnavailable ? {
                        MetadataOnboarding.primaryAction(for: app.activeProfile.mode, router: router)
                    } : nil,
                    secondaryActionLabel: model.needsKey
                        ? MetadataOnboarding.secondaryLabel(for: app.activeProfile.mode) : nil,
                    secondaryAction: model.needsKey ? {
                        MetadataOnboarding.secondaryAction(for: app.activeProfile.mode, router: router)
                    } : nil
                ) {
                    Task { await model.scopeChanged() }
                } content: { _ in EmptyView() }
                    .containerRelativeFrame(.vertical)
                    // The rail sends Right here explicitly (see `SearchRail`): capped to one viewport, this
                    // card sits level with only the top of a rail that keeps scrolling.
                    .focused($focusedRail, equals: SearchRail.resultsStateID)
            }
        }
        .frame(maxWidth: .infinity)
        .focusSection()
        .countsRenders("SearchResults")
    }

    private func slice(_ results: [SearchItem], generation: Int) -> SearchResultsSlice {
        sliced.update(results, generation: generation, cap: Self.maxItems, destination: model.destination)
        return sliced
    }

    private var emptyMessage: String {
        if model.peopleUnavailable {
            return String(
                localized: "People search isn’t available for this profile. Switch to Owner to browse people and filmographies.",
                locale: locale
            )
        }
        if model.needsKey { return MetadataOnboarding.message(for: app.activeProfile.mode) }
        return model.destination == .people
            ? AppLocalization.string("No people found. Try another name.", locale: locale)
            : AppLocalization.string("No results. Try another category or title.", locale: locale)
    }

    private var emptyActionLabel: String? {
        if model.peopleUnavailable { return MetadataOnboarding.primaryLabel(for: app.activeProfile.mode) }
        return model.needsKey ? MetadataOnboarding.primaryLabel(for: app.activeProfile.mode) : nil
    }

    private func pageFailure(_ failure: SearchModel.PageFailure) -> some View {
        Button { Task { await model.retryFailedPage() } } label: {
            VStack(spacing: 8) {
                Label("Couldn’t load more", systemImage: "wifi.exclamationmark").font(.headline)
                Text(failure.message).font(.callout).foregroundStyle(.secondary)
                Text("Retry").font(.callout.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Couldn’t load more. \(failure.message) Retry.")
        .accessibilityIdentifier("search_page_retry")
    }

    /// What VoiceOver speaks for a result cell — the cell, not the card inside it, is the accessibility
    /// element, so the label has to be supplied to the grid.
    private func voiceOverLabel(for item: SearchItem) -> String {
        switch item {
        case .media(let media): return PosterCard.voiceOverLabel(media, score: app.cardScore(media))
        case .person(let person): return person.name
        }
    }

    private func accessibilityID(for item: SearchItem) -> String {
        switch item {
        case .media(let media): return media.identifier.posterAccessibilityID
        case .person(let person): return "person_\(person.id.rawValue)"
        }
    }

    /// Poster/profile URL for the grid's off-screen prefetch.
    private func posterURL(for item: SearchItem) -> URL? {
        switch item {
        case .media(let media):
            return PosterCard.posterURL(media, images: app.images, width: 200, displayScale: displayScale)
        case .person(let person):
            return app.images.profile(person.profilePath)
        }
    }

    /// Navigate on cell selection (the hosted card can't reach the outer stack via a NavigationLink).
    private func select(_ item: SearchItem) {
        switch item {
        case .media(let media): router.push(media)
        case .person(let person): router.push(PersonRoute(id: person.id))
        }
    }

    @ViewBuilder
    private func resultCard(_ result: SearchItem, focused: Bool) -> some View {
        switch result {
        case .media(let item):
            PosterCard(item: item, images: app.images, width: 200, staticFocus: focused).environment(app)
        case .person(let person):
            PersonCard(id: person.id, name: person.name, subtitle: person.knownForDepartment ?? "",
                       profilePath: person.profilePath, images: app.images, width: 200,
                       staticFocus: focused).environment(app)
        }
    }
}

/// The left filter rail — its OWN view (not a function inlined into `SearchView.body`) so it re-renders only
/// when its inputs change (scope · chips · the active filter), NOT on every grid paging update. Inlined, it
/// rebuilt all ~33 focusable buttons each time a page loaded during scroll — the hitch that made scrolling
/// feel slow while the rail was on screen (rapid paging near the top, where the feed is still small).
/// Content-sized so it scrolls WITH the page (and the search field above it), as before.
private struct SearchRail: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model }

    let model: SearchModel
    @FocusState.Binding var focusedRail: String?

    var body: some View {
        railItems
            .frame(width: 320, alignment: .topLeading)
            .padding(.horizontal, 24).padding(.vertical, 16)
            // Reaching the rail from the grid lands geometrically on the nearest filter; on a fresh entry (no
            // rail item was focused) snap to the ACTIVE filter instead. nil old value = came from the grid.
            .onChange(of: focusedRail) { old, new in
                guard old == nil, let new else { return }
                let target = activeRailID
                if new != target { focusedRail = target }
            }
            .focusSection()
            // Right from any category reaches the empty/error card, however far down the rail it is. The
            // card is capped to one viewport, so from a category below its bottom edge the focus engine
            // found nothing to the right and Retry was unreachable.
            .onMoveCommand { direction in
                guard direction == .right else { return }
                if case .loaded = model.state { return }
                focusedRail = Self.resultsStateID
            }
            // `.contain` keeps the rail a CONTAINER. An accessibility modifier on a multi-child view
            // otherwise collapses the subtree into one leaf element, which hid every scope/genre/recipe
            // filter from VoiceOver (and from XCUITest) even though they render and take focus normally.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("explore_chips")
    }

    /// The rail id for the currently-active filter (suggestions → recipe → genre → scope fallback).
    private var activeRailID: String { Self.activeRailID(model) }

    static func activeRailID(_ model: SearchModel) -> String {
        if model.destination == .people { return "search_destination_people" }
        if model.activeSuggestions { return "suggestions" }
        return model.activeRecipe.map { "recipe_chip_\($0.id)" }
            ?? model.activeGenre.map { "genre_chip_\($0.id)" }
            ?? "search_scope_\(model.scope.rawValue)"
    }

    /// The focus id of the empty/error card beside the rail.
    static let resultsStateID = "results_state"

    /// Scope facets · genre chips · recipe chips (DT-A). FIXED spacing (not flexible spacers) so the rail's
    /// height is constant — it must not stretch as the posters load and grow the HStack.
    @ViewBuilder private var railItems: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(SearchModel.Destination.allCases) { destination in
                GenreRailButton(name: destination.title, selected: model.destination == destination,
                                onFocus: {}, action: { model.setDestination(destination) })
                    .focused($focusedRail, equals: "search_destination_\(destination.rawValue)")
                    .accessibilityIdentifier("search_destination_\(destination.rawValue)")
            }
            if model.destination == .titles {
            ForEach(SearchScope.allCases) { facet in
                GenreRailButton(name: facet.title, selected: model.scope == facet,
                                onFocus: { model.focusScope() },
                                action: { Task { await model.setScope(facet) } })
                    .focused($focusedRail, equals: "search_scope_\(facet.rawValue)")
                    .accessibilityIdentifier("search_scope_\(facet.rawValue)")
            }
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1).padding(.vertical, 4)
            GenreRailButton(name: "Filters",
                            selected: !model.selectedFacets.isEmpty,
                            onFocus: {}, action: { model.presentsFilters = true })
                .focused($focusedRail, equals: "search_filters")
                .accessibilityLabel(filterAccessibilityLabel)
                .accessibilityIdentifier("search_filters")
            // "Your Suggestions" — the default personalized feed, first of the browse categories.
            GenreRailButton(name: "Your Suggestions", selected: model.activeSuggestions,
                            onFocus: { model.focusSuggestions() },
                            action: { Task { await model.exploreSuggestions() } })
                .focused($focusedRail, equals: "suggestions")
                .accessibilityIdentifier("suggestions")
            ForEach(model.chips) { genre in
                GenreRailButton(name: genre.name, selected: model.activeGenre?.id == genre.id,
                                onFocus: { model.focusGenre(genre) },
                                action: { Task { await model.explore(genre) } })
                    .focused($focusedRail, equals: "genre_chip_\(genre.id)")
                    .accessibilityIdentifier("genre_chip_\(genre.id)")
            }
            // Recipe chips (DT-A) — curated deterministic categories below the genres.
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1).padding(.vertical, 4)
            ForEach(model.recipeChips) { recipe in
                GenreRailButton(name: recipe.title, selected: model.activeRecipe?.id == recipe.id,
                                onFocus: { model.focusRecipe(recipe) },
                                action: { Task { await model.exploreRecipe(recipe) } })
                    .focused($focusedRail, equals: "recipe_chip_\(recipe.id)")
                    .accessibilityIdentifier("recipe_chip_\(recipe.id)")
            }
            }
        }
    }

    private var filterAccessibilityLabel: String {
        guard !model.selectedFacets.isEmpty else { return String(localized: "Filters") }
        return String.localizedStringWithFormat(
            String(localized: "Filters, %d selected"), model.selectedFacets.count
        )
    }
}

private struct GenreRailButton: View {
    let name: String
    let selected: Bool
    let onFocus: () -> Void
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(LocalizedStringKey(name)) }
            .buttonStyle(GenreRailStyle(selected: selected, onFocus: onFocus))
            .focusEffectDisabled()
            // The active filter is shown by a fill alone; say it too.
            .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct GenreRailStyle: ButtonStyle {
    let selected: Bool
    let onFocus: () -> Void
    func makeBody(configuration: Configuration) -> some View {
        RailLabel(configuration: configuration, selected: selected, onFocus: onFocus)
    }

    private struct RailLabel: View {
        let configuration: ButtonStyle.Configuration
        let selected: Bool
        let onFocus: () -> Void
        @Environment(\.isFocused) private var focused: Bool

        private var fill: AnyShapeStyle {
            if focused { return AnyShapeStyle(.white) }
            return selected ? AnyShapeStyle(.white.opacity(0.18)) : AnyShapeStyle(.clear)
        }

        var body: some View {
            configuration.label
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 10).fill(fill))
                .foregroundStyle(focused ? Color.black : (selected ? Color.white : Color.secondary))
                .animation(.easeOut(duration: 0.12), value: focused)
                .onChange(of: focused) { _, isFocused in if isFocused { onFocus() } }
        }
    }
}
