import DenKit
import DenLibraryClient
import SwiftUI

struct MobileSearchView: View {
    let state: MobileAppState
    let library: LibraryModel
    let focusRequest: Int
    let route: MobileSearchRoute?
    #if DEBUG
    let presentationObserver: ((MobileSearchPresentation.Snapshot) -> Void)?
    #endif
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var model = MobileSearchModel()
    @State private var requestGate = MobilePresentationRequestGate()
    @State private var retry = 0
    @State private var showsFilters = false
    @State private var deferredFocus = MobileDeferredAction()
    @FocusState private var searchFocused: Bool

    #if DEBUG
    init(
        state: MobileAppState, library: LibraryModel, focusRequest: Int, route: MobileSearchRoute?,
        model: MobileSearchModel = MobileSearchModel(),
        presentationObserver: ((MobileSearchPresentation.Snapshot) -> Void)? = nil
    ) {
        self.state = state
        self.library = library
        self.focusRequest = focusRequest
        self.route = route
        self.presentationObserver = presentationObserver
        _model = State(initialValue: model)
    }
    #endif

    private var context: MobileContentContext { MobileContentContext(state: state, library: library) }
    private var allowsRemoteSearch: Bool { state.allowsRemoteSearch }
    private var presentedDestination: MobileSearchModel.Destination {
        MobileSearchPresentation.destination(model.destination, allowsRemoteSearch: state.allowsPeopleSearch)
    }
    #if DEBUG
    private var presentationSnapshot: MobileSearchPresentation.Snapshot {
        let phase: MobileSearchPresentation.Phase = switch model.phase(
            forPresentationRevision: library.presentationRevision
        ) {
        case .idle: .idle
        case .loading: .loading
        case .loaded: .loaded
        case .failed: .failed
        }
        return MobileSearchPresentation.Snapshot(
            destination: presentedDestination, allowsRemoteSearch: allowsRemoteSearch,
            showsDestinationMenu: state.allowsPeopleSearch,
            showsLocalOnlyLanding: !allowsRemoteSearch && (model.destination == .people || phase == .idle),
            phase: phase
        )
    }
    #endif
    private var inset: CGFloat { horizontalSizeClass == .regular ? 28 : 16 }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            searchField(query: Binding(
                get: { model.query },
                set: { value in
                    guard value != model.query else { return }
                    model.inputChanged()
                    model.query = value
                }
            ))
            searchToolbar
            if presentedDestination == .explore, !model.selectedFacets.isEmpty { selectedFacets }
            results
        }
        .background(MobileTheme.background)
        .mobileScrollNamespace("search:\(context.authority)")
        .task(id: PresentationRequest(value: request, active: presentationActivity.allowsWork)) {
            let submittedRequest = request
            guard requestGate.admit(
                lane: "search", key: submittedRequest, activity: presentationActivity
            ) else {
                if !presentationActivity.allowsWork { model.invalidate() }
                return
            }
            var didComplete = false
            defer {
                if !didComplete { requestGate.abandon(lane: "search", key: submittedRequest) }
            }
            if !state.allowsPeopleSearch { model.restrictToTitleSearch() }
            model.inputChanged()
            MobilePresentationWorkAudit.record(.resolve, surface: "search")
            let access = state.searchAccess(for: library)
            let submittedPresentationRevision = library.presentationRevision
            await model.submit(
                state: state, access: access,
                presentationRevision: submittedPresentationRevision,
                policyRevision: submittedRequest.presentationPolicyRevision,
                restoreRevision: submittedRequest.presentationRestoreRevision,
                permits: state.searchPermits(for: library)
            )
            guard !Task.isCancelled, presentationActivity.allowsWork else { return }
            requestGate.complete(lane: "search", key: submittedRequest)
            didComplete = true
        }
        .onAppear {
            ScreenMetrics.enter(.search)
            #if DEBUG
            presentationObserver?(presentationSnapshot)
            #endif
            applyRouteIfNeeded()
            // Let the retained tab become visible before UIKit mounts the keyboard/search-input hierarchy. Doing
            // both in the selection transaction produced the trace's sole 66.7 ms navigation hitch.
            deferredFocus.schedule(after: MobileSearchPresentation.initialFocusDelay) {
                searchFocused = true
            }
        }
        .onDisappear {
            deferredFocus.cancel()
            requestGate.suspend(lane: "search", key: request)
            model.invalidate()
            ScreenMetrics.leave(.search)
        }
        .onChange(of: focusRequest) { _, _ in
            applyRouteIfNeeded()
            searchFocused = true
        }
        .onChange(of: context) { _, _ in
            model.resetForContentContextChange()
            if !state.allowsPeopleSearch { model.restrictToTitleSearch() }
        }
        #if DEBUG
        .onChange(of: presentationSnapshot) { _, snapshot in presentationObserver?(snapshot) }
        #endif
        .onChange(of: library.presentationRevision) { _, _ in
            let needsReload = model.resetForPresentationAuthorityChange(
                presentationRevision: library.presentationRevision,
                policyRevision: library.presentationPolicyRevision,
                restoreRevision: library.presentationRestoreRevision,
                permits: state.searchPermits(for: library)
            )
            // An authority replacement can arrive before SwiftUI schedules the task for its changed request key.
            // Rearming once here makes revocation and restored approval deterministic. Restricted searches use
            // the synced library source, so approval-only recovery remains local and does no network I/O.
            if needsReload { retry &+= 1 }
        }
        .onChange(of: model.phase) { _, _ in
            auditPublishedResults()
        }
        .onChange(of: model.isRefreshing) { _, _ in
            auditPublishedResults()
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            guard !active else { return }
            requestGate.suspend(lane: "search", key: request)
            model.invalidate()
        }
        .sheet(isPresented: $showsFilters) { filterSheet }
        .accessibilityIdentifier("mobile_search")
    }

    private func auditPublishedResults() {
        let identifiers = model.visibleItems.compactMap { result -> String? in
            guard case .media(let item) = result else { return nil }
            return "\(item.mediaType.rawValue):\(item.tmdbID.rawValue)"
        }.joined(separator: ",")
        MobilePresentationWorkAudit.record(.publish, surface: "search", value: identifiers)
    }

    private func applyRouteIfNeeded() {
        guard let route else { return }
        model.apply(
            route,
            hiddenGenres: Set(state.pairedLibrarySession?.playbackPreferences?.excludedGenreIDs ?? [])
        )
        if !state.allowsPeopleSearch { model.restrictToTitleSearch() }
    }

    private func searchField(query: Binding<String>) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(MobileTheme.muted)
                .accessibilityHidden(true)
            TextField(
                localized(presentedDestination == .people ? "Search people" : "Movies, series, moods…"),
                text: query
            )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .accessibilityLabel(localized(
                    presentedDestination == .people ? "Search people" : "Search movies and series"
                ))
                .accessibilityIdentifier("mobile_search_field")
            if !query.wrappedValue.isEmpty {
                Button {
                    query.wrappedValue = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(MobileTheme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
            if state.allowsPeopleSearch { destinationMenu }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
        .mobileGlassField()
        .padding(.horizontal, inset)
        .padding(.top, 8)
    }

    private var destinationMenu: some View {
        Menu {
            destinationChoice("Titles", systemImage: "rectangle.stack", destination: .explore)
            if MobileSearchPresentation.destinations(allowsRemoteSearch: state.allowsPeopleSearch).contains(.people) {
                destinationChoice("People", systemImage: "person.2", destination: .people)
            }
        } label: {
            Image(systemName: presentedDestination == .people ? "person.2.fill" : "rectangle.stack.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(MobileTheme.muted)
                .frame(width: 30, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Search category, \(destinationTitle)")
        .accessibilityHint("Choose between titles and people")
        .accessibilityIdentifier("mobile_search_destination_menu")
    }

    private func destinationChoice(
        _ title: String, systemImage: String, destination: MobileSearchModel.Destination
    ) -> some View {
        Button {
            model.setDestination(destination)
            searchFocused = true
        } label: {
            if model.destination == destination {
                Label(localized(title), systemImage: "checkmark")
            } else {
                Label(localized(title), systemImage: systemImage)
            }
        }
        .accessibilityIdentifier("mobile_search_destination_\(destination.rawValue)")
    }

    private var destinationTitle: String {
        localized(presentedDestination == .people ? "People" : "Titles")
    }

    private var request: Request {
        Request(
            query: model.effectiveQuery, scope: model.scope, destination: presentedDestination,
            facets: model.selectedFacets.map(\.id), context: context,
            libraryRevision: state.allowsPeopleSearch ? 0 : library.searchableContentRevision,
            presentationPolicyRevision: library.presentationPolicyRevision,
            presentationRestoreRevision: library.presentationRestoreRevision, retry: retry
        )
    }

    private var searchToolbar: some View {
        Group {
            if presentedDestination == .explore {
                HStack(spacing: 8) {
                    MobileValueTabs(
                        selection: Binding(
                            get: { model.scope },
                            set: { model.setScope($0); searchFocused = true }
                        ),
                        values: TitleSearchScope.allCases,
                        accessibilityLabel: "Search type", accessibilityID: "mobile_search_scope",
                        title: scopeTitle, valueID: { $0.rawValue }
                    )

                    Button { showsFilters = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "line.3.horizontal.decrease")
                            Text(filterTitle)
                        }
                        .frame(minHeight: MobileTabMetrics.minimumHeight)
                    }
                    .buttonStyle(.denGlass)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(filterAccessibilityLabel)
                    .accessibilityIdentifier("mobile_search_more_filters")
                }
            }
        }
        .frame(maxWidth: 600)
        .padding(.horizontal, inset)
        .padding(.top, presentedDestination == .explore ? 10 : 0)
    }

    private func scopeTitle(_ scope: TitleSearchScope) -> String {
        switch scope {
        case .all: localized("All")
        case .movies: localized("Movies")
        case .series: localized("Series")
        }
    }

    private var filterTitle: String {
        model.selectedFacets.isEmpty
            ? localized("Filters")
            : MobileLocalization.format("Filters %d", locale: locale, model.selectedFacets.count)
    }

    private var filterAccessibilityLabel: String {
        model.selectedFacets.isEmpty
            ? localized("Filters")
            : MobileLocalization.format("Filters, %d selected", locale: locale, model.selectedFacets.count)
    }

    private var facets: [SearchFacet] {
        SearchFacet.catalog(
            mediaType: model.scope.mediaType,
            hiddenGenres: Set(state.pairedLibrarySession?.playbackPreferences?.excludedGenreIDs ?? [])
        )
    }

    private var quickFacets: [SearchFacet] {
        let groups: [SearchFacet.Group] = [.mood, .recipe, .genre]
        return groups.flatMap { group in Array(facets.filter { $0.group == group }.prefix(2)) }
    }

    private var selectedFacets: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.selectedFacets) { facet in
                    Button { model.toggle(facet) } label: {
                        Label(facetLabel(facet), systemImage: "xmark")
                    }
                    .buttonStyle(.denGlassProminent)
                    .accessibilityLabel(MobileLocalization.format(
                        "Remove %@ filter", locale: locale, facetLabel(facet)
                    ))
                }
                Button("Clear") { model.clearFacets() }
                    .buttonStyle(.plain)
                    .foregroundStyle(MobileTheme.muted)
            }
            .padding(.horizontal, inset)
            .padding(.vertical, 9)
        }
        .accessibilityIdentifier("mobile_search_selected_facets")
    }

    private func facetButton(_ facet: SearchFacet) -> some View {
        let selected = model.selectedFacets.contains(facet)
        return Button(facetLabel(facet)) { model.toggle(facet) }
            .buttonStyle(selected ? .denGlassProminent : .denGlass)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("mobile_search_facet_\(facet.id)")
    }

    private var filterSheet: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(SearchFacet.Group.allCases) { group in
                        let values = facets.filter { $0.group == group }
                        if !values.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(localized(group.rawValue))
                                    .font(.headline)
                                    .padding(.horizontal, 2)
                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: 118), spacing: 8)],
                                    alignment: .leading, spacing: 8
                                ) {
                                    ForEach(values) { facet in facetButton(facet) }
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(MobileTheme.background)
            .navigationTitle("Browse")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { showsFilters = false }
                }
                if !model.selectedFacets.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Clear") { model.clearFacets() }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("mobile_search_filter_sheet")
    }

    private func localized(_ key: String) -> String {
        MobileLocalization.string(key, locale: locale)
    }

    private func facetLabel(_ facet: SearchFacet) -> String {
        facet.displayLabel(locale: locale, translate: localized)
    }

    @ViewBuilder private var results: some View {
        if !allowsRemoteSearch, model.destination == .people {
            localLibrarySearchLanding
        } else {
            resultsForCurrentDestination
        }
    }

    @ViewBuilder private var resultsForCurrentDestination: some View {
        switch model.phase(forPresentationRevision: library.presentationRevision) {
        case .idle:
            if presentedDestination == .explore, allowsRemoteSearch {
                exploreLanding
            } else if !allowsRemoteSearch {
                localLibrarySearchLanding
            } else {
                ContentUnavailableView(
                    "Find people", systemImage: "person.2",
                    description: Text("Search actors, directors, writers and creators by name.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .loading:
            skeletonGrid
        case .loaded:
            let items = model.visibleItems(
                forPresentationRevision: library.presentationRevision
            )
            if items.isEmpty {
                ContentUnavailableView.search(text: model.query)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                resultGrid(items)
            }
        case .failed(let cause):
            ContentUnavailableView {
                Label("Couldn’t load search results", systemImage: "wifi.exclamationmark")
            } description: { DenErrorCauseText(cause, note: "Your Library tab remains available.") }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                Button("Try Again") { retry &+= 1 }
                    .buttonStyle(.borderedProminent)
                    .padding(.bottom, 32)
            }
        }
    }

    private var localLibrarySearchLanding: some View {
        ContentUnavailableView(
            "Search this profile’s library", systemImage: "magnifyingglass",
            description: Text("For privacy, this profile searches only titles already synced to its library.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("mobile_search_local_only")
    }

    private var exploreLanding: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ContentUnavailableView(
                    "Find something to watch", systemImage: "magnifyingglass",
                    description: Text("Search by name, year, country, decade or theme.")
                )
                .frame(maxWidth: .infinity)

                Text("Explore by mood")
                    .font(.headline)
                    .foregroundStyle(MobileTheme.foreground)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickFacets) { facet in facetButton(facet) }
                    }
                }
                .accessibilityIdentifier("mobile_search_suggested_facets")
            }
            .padding(.horizontal, inset)
            .padding(.top, 22)
            .padding(.bottom, 24)
        }
        .mobileScrollRestoration("vertical")
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("mobile_search_explore_landing")
    }

    private func resultGrid(_ items: [SearchItem]) -> some View {
        ScrollView {
            LazyVStack(spacing: 24) {
                MobileWindowedLazyVGrid(
                    items, id: { $0.id }, columns: MobilePosterGridLayout.columns(horizontalSizeClass),
                    alignment: .leading, spacing: 24,
                    content: { result in
                        switch result {
                        case .media(let item):
                            MobilePosterCard(
                                state: state, library: library, item: item,
                                allowsDiscovery: allowsRemoteSearch, context: context, width: nil
                            )
                        case .person(let person):
                            MobileSearchPersonCard(
                                person: person, state: state, library: library, context: context
                            )
                        }
                    }, placeholder: { result in
                        switch result {
                        case .media:
                            MobilePosterGridPlaceholder()
                        case .person:
                            VStack(spacing: 10) {
                                Color.clear.aspectRatio(1, contentMode: .fit)
                                Color.clear.frame(height: 38)
                                Color.clear.frame(height: 16)
                            }
                            .hidden()
                        }
                    }
                )
                if model.hasMoreVisibleItems {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .id("search-results-\(model.visibleLimit)")
                        .onAppear { model.loadNextVisibleSlice() }
                        .accessibilityLabel("Loading more results")
                }
            }
            .padding(.horizontal, inset)
            .padding(.vertical, 12)
        }
        .mobileScrollRestoration("vertical")
        .overlay(alignment: .topTrailing) {
            if model.isRefreshing {
                ProgressView().controlSize(.small).padding(.trailing, inset).accessibilityLabel("Updating results")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("mobile_search_results")
    }

    private var skeletonGrid: some View {
        ScrollView {
            LazyVGrid(
                columns: MobilePosterGridLayout.columns(horizontalSizeClass),
                alignment: .leading, spacing: 24
            ) {
                ForEach(0..<8, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        MobileArtworkSkeleton()
                            .aspectRatio(2 / 3, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
                        RoundedRectangle(cornerRadius: 6).fill(MobileTheme.line)
                            .frame(maxWidth: .infinity).frame(height: 14)
                    }
                }
            }
            .padding(.horizontal, inset)
            .padding(.vertical, 12)
        }
        .mobileScrollRestoration("vertical")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading search results")
    }

    private struct Request: Hashable {
        let query: String
        let scope: TitleSearchScope
        let destination: MobileSearchModel.Destination
        let facets: [String]
        let context: MobileContentContext
        let libraryRevision: Int
        let presentationPolicyRevision: Int
        let presentationRestoreRevision: Int
        let retry: Int
    }

    private struct PresentationRequest: Hashable {
        let value: Request
        let active: Bool
    }
}
