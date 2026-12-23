import Foundation
import os

/// How `snapshots` picks a lane: atlas's reading of the words (`SearchLane`), and the general lanes that start
/// beside it.
extension TitleSearchEngine {
    /// Every lane one search started, cancelled together once nobody reads the search: the next keystroke's
    /// search replaces it, and its TMDB, atlas, addon and hydration requests have no one left to answer. The
    /// lanes are unstructured tasks, so cancelling the search's own task alone leaves them running.
    final class LaneCancellation: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (cancelled: false, cancels: [@Sendable () -> Void]()))

        /// Keep `cancel` for later, or run it now when the search was already dropped.
        func hold(_ cancel: @escaping @Sendable () -> Void) {
            let now = state.withLock { state -> Bool in
                if !state.cancelled { state.cancels.append(cancel) }
                return state.cancelled
            }
            if now { cancel() }
        }

        func cancelAll() {
            let cancels = state.withLock { state in
                state.cancelled = true
                defer { state.cancels = [] }
                return state.cancels
            }
            cancels.forEach { $0() }
        }
    }

    /// The TMDB and addon lanes for one text, started together, and the semantic lane once the text is
    /// settled (`generalLanes`).
    struct GeneralLanes {
        let tmdb: Task<[SearchItem], any Error>
        let addon: Task<[SearchItem], Never>
        /// The semantic hits. From atlas's answer they are its cards as they came (a title and no poster);
        /// from the dataset addon's ids they are hydrated, since an id alone has nothing to draw.
        var semantic = Task<[SearchItem], Never> { [] }

        init(_ engine: TitleSearchEngine, _ query: TMDBTitleSearch.NormalizedQuery) {
            tmdb = Task { try await engine.tmdbHits(query.text, year: query.year) }
            addon = Task { await engine.addonHits(query.text) }
        }

        /// A lane the query did not take.
        func cancel() {
            tmdb.cancel()
            addon.cancel()
            semantic.cancel()
        }
    }

    /// How many semantic hits the general lanes take: atlas's own page size for `/index/query.json`, which is
    /// what `semanticSearch` gets when it asks without a limit.
    static let semanticDepth = 40

    /// The lanes general search runs over `text`: those `started` on the whole query when that is the text, or
    /// fresh ones for the words a facet left. For the whole query the semantic lane is atlas's answer, already
    /// asked (and possibly still arriving): `semanticSearch` asks the same `/index/query.json`, so asking again —
    /// even when that answer is missing because atlas failed or the search was typed past — only makes atlas embed
    /// the words twice.
    func generalLanes(for text: String, query: String, started: GeneralLanes, answer: Task<AtlasQueryAnswer?, Never>,
                      holding cancellation: LaneCancellation) -> (TMDBTitleSearch.NormalizedQuery, GeneralLanes) {
        let normalized = TMDBTitleSearch.normalize(text)
        var lanes = started
        if text != query {
            started.cancel()
            lanes = GeneralLanes(self, normalized)
        }
        lanes.semantic = atlasQuery != nil && normalized.text == TMDBTitleSearch.normalize(query).text
            ? Task { (await answer.value?.cards ?? []).prefix(Self.semanticDepth).map(SearchItem.media) }
            : Task { await self.semanticHits(normalized.text) }
        cancellation.hold { [lanes] in lanes.cancel() }
        return (normalized, lanes)
    }

    /// Search for a restricted profile: atlas's title-name matches, then its reading of the words (the facet lane
    /// when it routes there, else the semantic hits), each already filtered by the profile's policy before atlas
    /// ranked and paged it. No TMDB, addon or person lane runs, and the fused-result cache is
    /// neither read nor written, so nothing Owner searched can reach this profile and nothing it finds can reach Owner.
    public func eligibleStream(_ query: String) -> AsyncThrowingStream<[SearchItem], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let text = TMDBTitleSearch.normalize(query).text
                    guard text.count >= 2 else { continuation.finish(); return }
                    guard let atlasTitleSearch = self.atlasTitleSearch,
                          let atlasQuery = self.atlasQuery else {
                        throw AtlasPresentationError.unavailable
                    }
                    async let named = atlasTitleSearch(text)
                    let answer = try await atlasQuery(query)
                    var ids = try await named
                    switch SearchLane.route(query, answer: answer) {
                    case .facet:
                        guard let facetFilter = self.facetFilter else {
                            throw AtlasPresentationError.unavailable
                        }
                        ids += SearchLane.facetTitles(try await facetFilter(query), answer: answer)
                    case .general:
                        ids += (answer?.cards ?? []).prefix(Self.semanticDepth).map(\.identifier)
                    }
                    var seen = Set<MediaIdentifier>()
                    let unique = ids.filter { seen.insert($0).inserted }
                    continuation.yield(await self.items(for: unique, limit: unique.count).map(SearchItem.media))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A restricted profile's search with its own titles: each `eligibleStream` batch followed by the `approved`
    /// titles (the profile's library, already cut to what its authority presents) whose name matches `query`.
    /// Atlas missing or failing is logged and leaves those titles, as Den Web answers a fail-closed search without
    /// atlas with no remote hits rather than an error. The error is thrown only when no approved title matches, so a
    /// search with nothing to show still says it failed.
    public func eligibleStream(_ query: String,
                               approved: [MediaItem]) -> AsyncThrowingStream<[SearchItem], any Error> {
        Self.eligibleStream(eligibleStream(query), approved: approved, query: query)
    }

    /// The same, over an `eligibleStream` a caller already holds (the TV's arrives through its `Discovery`).
    public static func eligibleStream(_ eligible: AsyncThrowingStream<[SearchItem], any Error>,
                                      approved: [MediaItem],
                                      query: String) -> AsyncThrowingStream<[SearchItem], any Error> {
        AsyncThrowingStream { continuation in
            let relay = Task {
                var yielded = false
                do {
                    for try await batch in eligible {
                        yielded = true
                        continuation.yield(Self.withApprovedMatches(batch, approved: approved, query: query))
                    }
                    if !yielded {
                        let own = Self.withApprovedMatches([], approved: approved, query: query)
                        if !own.isEmpty { continuation.yield(own) }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    DenLog.shared.warning(.addon, "restricted search: atlas failed (\(DenLog.errorClass(error))) — "
                                          + "the profile's own titles only")
                    let own = Self.withApprovedMatches([], approved: approved, query: query)
                    if own.isEmpty { continuation.finish(throwing: error); return }
                    continuation.yield(own)
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in relay.cancel() }
        }
    }

    /// `remote` followed by each `approved` title whose folded name contains the query's, not already in `remote`.
    /// A query shorter than two characters adds none.
    public static func withApprovedMatches(_ remote: [SearchItem], approved: [MediaItem], query: String,
                                           mediaType: MediaType? = nil) -> [SearchItem] {
        let needle = TMDBTitleSearch.foldedTitle(TMDBTitleSearch.normalize(query).text)
        guard needle.count >= 2 else { return remote }
        var seen = Set(remote.compactMap(\.mediaIdentifier))
        let own = approved.filter { item in
            (mediaType == nil || item.mediaType == mediaType)
                && TMDBTitleSearch.foldedTitle(item.title).contains(needle)
                && seen.insert(item.identifier).inserted
        }
        return remote + own.map(SearchItem.media)
    }

    /// The facet lane's results when atlas routes `query` there and it holds anything; otherwise no results and
    /// the text general search runs over. A facet that matched nothing whole still leaves words worth searching:
    /// "80s tilda swinton" is a person, and asking TMDB for the whole string finds no one.
    func routed(_ query: String, answer: AtlasQueryAnswer?) async -> (facet: [SearchItem], text: String) {
        switch SearchLane.route(query, answer: answer) {
        case .general(let text):
            return ([], text)
        case .facet(let reading):
            let merged = await facetSearchResults(query: query, reading: reading, answer: answer)
            if !merged.isEmpty { return (merged, query) }
            guard case .general(let rest) = SearchLane.fallThrough(query, reading: reading) else { return ([], query) }
            return ([], rest)
        }
    }
}
