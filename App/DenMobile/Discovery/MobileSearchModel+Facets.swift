import DenKit
import Foundation

/// One page of Search's facet browse. `isEnd` is the source running out, which a page whose titles were all
/// filtered away is not.
struct MobileFacetPage: Sendable {
    let items: [MediaItem]
    let isEnd: Bool
}

typealias MobileFacetPager = @Sendable (Int) async throws -> MobileFacetPage

/// Where the running facet browse stands. `ended` is true when no browse is running or its source has no further
/// page.
struct MobileFacetBrowse {
    var pager: MobileFacetPager?
    var page = 0
    var permits: @MainActor (MediaIdentifier) -> Bool = { _ in true }
    var load: Task<Void, Never>?
    var ended = true
}

extension MobileSearchModel {
    private static let maxFacetPagesPerLoad = 3

    private struct FacetRead {
        let items: [MediaItem]
        let page: Int
        let ended: Bool
    }

    /// Reads facet pages after `page` until one carries a title the viewer may see or the browse ends. A page
    /// whose titles are all filtered out must skip ahead rather than end the scroll; one call is bounded.
    private func readFacetPages(
        _ pager: MobileFacetPager, after page: Int, permits: @MainActor (MediaIdentifier) -> Bool
    ) async throws -> FacetRead {
        var page = page
        var collected: [MediaItem] = []
        for _ in 0..<Self.maxFacetPagesPerLoad {
            page += 1
            let answer = try await pager(page)
            collected += answer.items
            if answer.isEnd { return FacetRead(items: collected, page: page, ended: true) }
            if collected.contains(where: { permits($0.identifier) }) { break }
        }
        return FacetRead(items: collected, page: page, ended: false)
    }

    /// Reads the browse's first pages and starts it, answering them as the one snapshot the search publishes.
    /// Nil when a newer search owns the model by the time they arrive.
    func beginFacetBrowse(
        _ pager: @escaping MobileFacetPager, permits: @escaping @MainActor (MediaIdentifier) -> Bool, expected: UInt64
    ) async throws -> AsyncThrowingStream<[SearchItem], Error>? {
        let first = try await readFacetPages(pager, after: 0, permits: permits)
        guard generation == expected, !Task.isCancelled else { return nil }
        facetBrowse = MobileFacetBrowse(pager: pager, page: first.page, permits: permits, ended: first.ended)
        return AsyncThrowingStream { continuation in
            continuation.yield(first.items.map(SearchItem.media))
            continuation.finish()
        }
    }

    /// Reads the next page the viewer can see once the grid has shown everything already fetched.
    func loadNextFacetPage() {
        guard let pager = facetBrowse.pager, !facetBrowse.ended, facetBrowse.load == nil else { return }
        let expected = generation
        let permits = facetBrowse.permits
        let paging = Perf.begin("mobile search facet page")
        facetBrowse.load = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if generation == expected { facetBrowse.load = nil } }
            do {
                let read = try await readFacetPages(pager, after: facetBrowse.page, permits: permits)
                guard generation == expected, !Task.isCancelled else {
                    Perf.discard(paging)
                    return
                }
                facetBrowse.page = read.page
                facetBrowse.ended = read.ended
                let known = Set(allItems.map(\.id))
                let added = read.items.filter { permits($0.identifier) }.map(SearchItem.media)
                    .filter { !known.contains($0.id) }
                allItems += added
                visibleLimit = allItems.count
                publish(.loaded(Array(allItems.prefix(visibleLimit))), refreshing: false)
                _ = Perf.end(paging, "appended \(added.count) facet titles")
            } catch is CancellationError {
                Perf.discard(paging)
            } catch {
                Perf.discard(paging)
                SearchFacet.logPageFailure(error, page: facetBrowse.page + 1)
            }
        }
    }

    func cancelFacetPaging() {
        facetBrowse.load?.cancel()
        facetBrowse = MobileFacetBrowse()
    }
}
