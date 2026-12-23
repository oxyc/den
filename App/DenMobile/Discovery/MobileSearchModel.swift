import DenKit
import Foundation
import Observation

/// Publishes at most one latest value per display frame. Producers may emit several cached/canonical snapshots
/// synchronously; replacing the pending value avoids rebuilding the complete Search grid for every intermediate.
@MainActor
final class MobileLatestSnapshotFrameCoalescer<Value> {
    private var pending: Value?
    private var frameTask: Task<Void, Never>?
    var hasPending: Bool { pending != nil }

    func submit(_ value: Value, publish: @escaping @MainActor (Value) -> Void) {
        pending = value
        guard frameTask == nil else { return }
        frameTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard let self, !Task.isCancelled else { return }
            let latest = pending
            pending = nil
            frameTask = nil
            if let latest { publish(latest) }
        }
    }

    func finish() async { await frameTask?.value }

    func cancel() {
        frameTask?.cancel()
        frameTask = nil
        pending = nil
    }
}

@MainActor
@Observable
final class MobileSearchModel {
    enum Destination: String, CaseIterable, Hashable {
        case explore
        case people
    }

    enum Phase: Equatable {
        case idle
        case loading
        case loaded([SearchItem])
        case failed(DenErrorCause)
    }

    var query = ""
    var scope: TitleSearchScope = .all
    var destination: Destination = .explore
    var selectedFacets: [SearchFacet] = []
    private(set) var phase: Phase = .idle
    private(set) var isRefreshing = false
    var visibleLimit = 24
    var facetBrowse = MobileFacetBrowse()
    private(set) var generation: UInt64 = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var snapshotCoalescer = MobileLatestSnapshotFrameCoalescer<[SearchItem]>()
    @ObservationIgnored var hasPendingSnapshotForTesting: Bool { snapshotCoalescer.hasPending }
    @ObservationIgnored private(set) var publicationRevision: UInt64 = 0
    @ObservationIgnored var allItems: [SearchItem] = []
    private(set) var publishedPresentationRevision: Int?
    @ObservationIgnored private var activePresentationRevision: Int?
    @ObservationIgnored private var activePolicyRevision: Int?
    @ObservationIgnored private var activeRestoreRevision: Int?

    var visibleItems: [SearchItem] {
        guard case .loaded(let items) = phase else { return [] }
        return items
    }

    func phase(forPresentationRevision revision: Int) -> Phase {
        guard publishedPresentationRevision == revision else {
            return effectiveQuery.count >= 2 ? .loading : .idle
        }
        return phase
    }

    func visibleItems(forPresentationRevision revision: Int) -> [SearchItem] {
        guard publishedPresentationRevision == revision else { return [] }
        return visibleItems
    }

    var hasMoreVisibleItems: Bool {
        guard case .loaded(let items) = phase else { return false }
        return items.count < allItems.count || !facetBrowse.ended
    }

    func loadNextVisibleSlice() {
        guard hasMoreVisibleItems else { return }
        if case .loaded(let items) = phase, items.count >= allItems.count {
            loadNextFacetPage()
            return
        }
        let paging = Perf.begin("mobile search paging")
        visibleLimit += 24
        publish(.loaded(Array(allItems.prefix(visibleLimit))), refreshing: false)
        _ = Perf.end(paging, "admitted next result slice")
    }

    /// Own the request instead of relying on a view task to eventually notice cancellation. This mirrors tvOS:
    /// every new key cancels the prior network/hydration tree immediately and generation-fences late answers.
    func submit(state: MobileAppState, access: TitleSearchService.Access,
                presentationRevision: Int? = nil, policyRevision: Int? = nil,
                restoreRevision: Int? = 0,
                permits: @escaping @MainActor (MediaIdentifier) -> Bool = { _ in true }) async {
        await runOwned { [weak self] in
            guard let self else { return }
            if effectiveQuery.count >= 2 {
                do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
                guard !Task.isCancelled else { return }
            }
            await search(
                state: state, access: access, presentationRevision: presentationRevision,
                policyRevision: policyRevision, restoreRevision: restoreRevision, permits: permits
            )
        }
    }

    /// Internal seam used by the model and cancellation regression tests.
    func runOwned(_ operation: @escaping @MainActor @Sendable () async -> Void) async {
        searchTask?.cancel()
        let task = Task { await operation() }
        searchTask = task
        await task.value
    }

    /// Called synchronously by the field/request binding, before any replacement debounce or network work starts.
    func inputChanged() { invalidate() }

    func search(
        state: MobileAppState, access: TitleSearchService.Access,
        snapshotOverride: AsyncThrowingStream<[SearchItem], Error>? = nil,
        facetPagerOverride: MobileFacetPager? = nil,
        presentationRevision: Int? = nil, policyRevision: Int? = nil,
        restoreRevision: Int? = 0,
        permits: @escaping @MainActor (MediaIdentifier) -> Bool = { _ in true }
    ) async {
        activePresentationRevision = presentationRevision
        activePolicyRevision = policyRevision
        activeRestoreRevision = restoreRevision
        generation &+= 1
        snapshotCoalescer.cancel()
        cancelFacetPaging()
        let expected = generation
        let trimmed = effectiveQuery
        guard trimmed.count >= 2 else {
            publish(.idle, refreshing: false)
            return
        }
        let timing = Perf.begin("mobile search query")
        let firstContent = Perf.begin("mobile search first content")
        var firstContentEnded = false
        if case .loaded = phase {
            if !isRefreshing { isRefreshing = true }
        } else {
            publish(.loading, refreshing: false)
        }
        do {
            let requestedScope: TitleSearchScope = destination == .people ? .all : scope
            let browsingFacets = destination == .explore
                && !SearchFacet.isTyping(query)
                && !selectedFacets.isEmpty
            var snapshots: AsyncThrowingStream<[SearchItem], Error>
            if let snapshotOverride {
                snapshots = snapshotOverride
            } else if browsingFacets, case .remote = access {
                let pager: MobileFacetPager
                if let facetPagerOverride {
                    pager = facetPagerOverride
                } else {
                    pager = await state.searchFacetPager(selectedFacets, scope: requestedScope)
                }
                guard let first = try await beginFacetBrowse(pager, permits: permits, expected: expected) else {
                    Perf.discard(firstContent)
                    Perf.discard(timing)
                    return
                }
                snapshots = first
            } else {
                snapshots = state.searchSnapshots(
                    trimmed, scope: requestedScope, access: access,
                    includesPreliminaryTitles: destination != .people
                )
            }
            var painted = false
            var received = false
            var firstSnapshot = true
            for try await raw in snapshots {
                received = true
                var items = raw
                if destination == .people {
                    items = items.filter { if case .person = $0 { return true }; return false }
                } else {
                    items = SearchFacet.narrowingTyped(items, query: query, facets: selectedFacets,
                                                       space: requestedScope.mediaType)
                }
                guard generation == expected, !Task.isCancelled else {
                    if !firstContentEnded { Perf.discard(firstContent) }
                    Perf.discard(timing)
                    return
                }
                let resetsWindow = firstSnapshot
                firstSnapshot = false
                snapshotCoalescer.submit(items) { [weak self] latest in
                    guard let self, self.generation == expected, !Task.isCancelled else { return }
                    // Apply the exact live authority at the actual frame publication boundary. Besides avoiding a
                    // second filter pass, this covers revocation after a snapshot was queued for the next frame.
                    let permitted = latest.filter { item in
                        guard case .media(let media) = item else { return true }
                        return permits(media.identifier)
                    }
                    self.replaceResults(
                        permitted, resetsWindow: resetsWindow,
                        preservesExistingOrder: !resetsWindow
                    )
                    if !painted {
                        _ = Perf.end(firstContent, "first result slice")
                        painted = true
                        firstContentEnded = true
                    }
                }
            }
            await snapshotCoalescer.finish()
            guard generation == expected, !Task.isCancelled else {
                if !painted { Perf.discard(firstContent) }
                Perf.discard(timing)
                return
            }
            if !received { replaceResults([]) }
            if !painted {
                _ = Perf.end(firstContent, "empty result")
                firstContentEnded = true
            }
            _ = Perf.end(timing, "settled")
        } catch is CancellationError {
            snapshotCoalescer.cancel()
            if !firstContentEnded { Perf.discard(firstContent) }
            Perf.discard(timing)
            // A newer query or profile context owns the replacement state.
        } catch {
            snapshotCoalescer.cancel()
            guard generation == expected, !Task.isCancelled else {
                if !firstContentEnded { Perf.discard(firstContent) }
                Perf.discard(timing)
                return
            }
            publish(.failed(DenErrorCopy.listPageCause(of: error)), refreshing: false)
            if !firstContentEnded { Perf.discard(firstContent) }
            _ = Perf.end(timing, "failed")
        }
    }

    func invalidate() {
        searchTask?.cancel()
        searchTask = nil
        snapshotCoalescer.cancel()
        cancelFacetPaging()
        generation &+= 1
        isRefreshing = false
    }

    func resetForContentContextChange() {
        generation &+= 1
        searchTask?.cancel()
        snapshotCoalescer.cancel()
        cancelFacetPaging()
        query = ""
        selectedFacets = []
        phase = .idle
        publishedPresentationRevision = nil
        activePresentationRevision = nil
        activePolicyRevision = nil
        activeRestoreRevision = nil
        isRefreshing = false
    }

    /// A same-profile policy/approval replacement keeps the query, filters and scroll destination, but the cards
    /// themselves belong to the old authority and must disappear before the replacement search starts. Clearing
    /// the bounded in-memory slice is synchronous and does not touch the raw library or transport caches.
    @discardableResult
    func resetForPresentationAuthorityChange(
        presentationRevision: Int, policyRevision: Int, restoreRevision: Int = 0,
        permits: (MediaIdentifier) -> Bool
    ) -> Bool {
        // SwiftUI may start the replacement `.task(id:)` before delivering `onChange`. That task stamps the same
        // authority synchronously at entry; treating the later callback as another replacement would cancel the
        // only fresh request and leave Search permanently loading under the new stamp.
        guard activePresentationRevision != presentationRevision
                || activePolicyRevision != policyRevision
                || activeRestoreRevision != restoreRevision else { return false }
        let policyChanged = activePolicyRevision != policyRevision
        let restoredApproval = activeRestoreRevision != restoreRevision
        activePresentationRevision = presentationRevision
        activePolicyRevision = policyRevision
        activeRestoreRevision = restoreRevision
        if !policyChanged, !restoredApproval {
            // A pure revocation can finish by filtering the bounded published slice. Keep a local query that has
            // not yielded yet alive: its live `permits` closure will apply the narrower authority before every
            // future submission. Cancelling it here left unrelated approved matches absent until another input.
            allItems.removeAll { item in
                if case .media(let media) = item { return !permits(media.identifier) }
                return false
            }
            publish(
                effectiveQuery.count >= 2 ? .loaded(Array(allItems.prefix(visibleLimit))) : .idle,
                refreshing: false
            )
            return false
        }
        snapshotCoalescer.cancel()
        cancelFacetPaging()
        generation &+= 1
        searchTask?.cancel()
        searchTask = nil
        if policyChanged {
            allItems = []
            visibleLimit = 24
        }
        let hasRequest = effectiveQuery.count >= 2
        if policyChanged {
            publish(hasRequest ? .loading : .idle, refreshing: false)
        } else if hasRequest {
            publish(.loaded(Array(allItems.prefix(visibleLimit))), refreshing: false)
        } else {
            publish(.idle, refreshing: false)
        }
        // A pure revocation is complete after the synchronous bounded filter above. A policy replacement or an
        // added approval must re-project the query so newly authorized local rows can appear. Identical control
        // polls advance none of these revisions and therefore do no work here.
        return hasRequest && (policyChanged || restoredApproval)
    }

    var effectiveQuery: String {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard destination == .explore else { return typed }
        // Picks stay out of the query while someone types (`SearchFacet.isTyping`): genres narrow the returned cards
        // (`SearchFacet.narrowingTyped`), the other picks wait until the field is cleared.
        guard !SearchFacet.isTyping(typed), !selectedFacets.isEmpty else { return typed }
        return selectedFacets.map(\.searchTerm).joined(separator: " ")
    }

    func setDestination(_ value: Destination) {
        guard destination != value else { return }
        generation &+= 1
        searchTask?.cancel()
        cancelFacetPaging()
        destination = value
        selectedFacets = []
        phase = .idle
        isRefreshing = false
    }

    /// A local-only profile has title records but no People provider. Retire an already-mounted People route
    /// synchronously when its authority is replaced instead of presenting its inevitable empty answer as a search.
    func restrictToTitleSearch() {
        setDestination(.explore)
    }

    func toggle(_ facet: SearchFacet) {
        invalidate()
        selectedFacets = SearchFacet.toggled(facet, in: selectedFacets)
    }

    func clearFacets() {
        invalidate()
        selectedFacets = []
    }

    func setScope(_ value: TitleSearchScope) {
        guard scope != value else { return }
        invalidate()
        scope = value
    }

    func apply(_ route: MobileSearchRoute, hiddenGenres: Set<Int> = []) {
        generation &+= 1
        searchTask?.cancel()
        cancelFacetPaging()
        destination = .explore
        scope = route.scope
        query = route.query
        let catalog = SearchFacet.catalog(mediaType: route.scope.mediaType, hiddenGenres: hiddenGenres)
        selectedFacets = route.facetID.flatMap { id in catalog.first { $0.id == id } }.map { [$0] } ?? []
        phase = .idle
        isRefreshing = false
    }

    func publish(_ next: Phase, refreshing: Bool) {
        var changed = false
        if publishedPresentationRevision != activePresentationRevision {
            publishedPresentationRevision = activePresentationRevision
            changed = true
        }
        if phase != next { phase = next; changed = true }
        if isRefreshing != refreshing { isRefreshing = refreshing; changed = true }
        if changed { publicationRevision &+= 1 }
    }

    func replaceResults(
        _ items: [SearchItem], resetsWindow: Bool = true,
        preservesExistingOrder: Bool = false
    ) {
        let previous = Dictionary(allItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let enriched = items.map { item in
            previous[item.id].map { item.preservingPresentation(from: $0) } ?? item
        }
        let stable: [SearchItem]
        if preservesExistingOrder {
            let byID = Dictionary(enriched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let retained = allItems.compactMap { byID[$0.id] }
            let retainedIDs = Set(retained.map(\.id))
            stable = retained + enriched.filter { !retainedIDs.contains($0.id) }
        } else {
            stable = enriched
        }
        if allItems == stable, case .loaded = phase {
            publish(phase, refreshing: false)
            return
        }
        allItems = stable
        if resetsWindow { visibleLimit = 24 }
        publish(.loaded(Array(stable.prefix(visibleLimit))), refreshing: false)
    }
}

private extension SearchItem {
    /// Progressive search may know ranking before artwork. Once a card has presentation metadata, a later sparse
    /// snapshot for the same typed identity must not make its poster/title visibly disappear.
    func preservingPresentation(from previous: SearchItem) -> SearchItem {
        switch (self, previous) {
        case (.media(let current), .media(let old)) where current.identifier == old.identifier:
            return .media(MediaItem(
                identifier: current.identifier,
                title: current.title.isEmpty ? old.title : current.title,
                overview: current.overview.isEmpty ? old.overview : current.overview,
                posterPath: current.posterPath ?? old.posterPath,
                backdropPath: current.backdropPath ?? old.backdropPath,
                voteAverage: current.voteAverage > 0 ? current.voteAverage : old.voteAverage,
                releaseDate: current.releaseDate ?? old.releaseDate,
                genreIDs: current.genreIDs.isEmpty ? old.genreIDs : current.genreIDs,
                originalLanguage: current.originalLanguage ?? old.originalLanguage,
                popularity: current.popularity > 0 ? current.popularity : old.popularity,
                adult: current.adult || old.adult,
                arrivesAt: current.arrivesAt ?? old.arrivesAt,
                ratingSource: current.voteAverage > 0 ? current.ratingSource : old.ratingSource,
                voteCount: current.voteCount ?? old.voteCount,
                primaryGenre: current.primaryGenre ?? old.primaryGenre
            ))
        case (.person(let current), .person(let old)) where current.id == old.id:
            return .person(Person(
                id: current.id, name: current.name.isEmpty ? old.name : current.name,
                biography: current.biography.isEmpty ? old.biography : current.biography,
                profilePath: current.profilePath ?? old.profilePath,
                knownForDepartment: current.knownForDepartment ?? old.knownForDepartment,
                birthday: current.birthday ?? old.birthday,
                placeOfBirth: current.placeOfBirth ?? old.placeOfBirth
            ))
        default:
            return self
        }
    }
}
