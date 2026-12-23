import Foundation

/// A selection only Atlas can answer did not produce an authoritative page. Callers must keep this distinct from
/// a successful empty page: there is no TMDB query that can stand in for a studio selection.
public enum AtlasFilterFeedError: Error, Equatable, Sendable {
    case atlasUnavailable
    case selectionUnsupported([String])
    case atlas(AddonError)
}

/// A paged browse over a TMDB `/discover` query, answered from den-atlas's filter wherever atlas can express the
/// query (`AtlasFilter.items(for:)`, or a recipe's `AtlasFilter.items(forRecipe:mediaType:)`), and from TMDB where it
/// cannot or does not answer.
///
/// atlas composes the row from the corpus's own genre, subgenre, country, language and decade, ordered by votes;
/// TMDB composes it from its looser tagging over everything it lists. So such a browse leads with atlas, and TMDB
/// takes over — for the rest of the browse — when atlas:
///
/// - is not there (no dataset addon answering index queries), or answers with an error or a 404 (an atlas from
///   before the filter routes);
/// - leaves a selected kind out (`ignored`, `kindsUnavailable`): its titles would not be the selection's;
/// - has nothing on the first page. A row TMDB could fill must not come up empty because the corpus is smaller.
///
/// Callers ask for pages 1, 2, 3… in turn, as they do TMDB's. atlas is read a page (24) further on each call; once
/// TMDB has taken over after `k` atlas pages, page `n` is TMDB's page `n - k`. Asking for page 1 starts over, atlas
/// first. Titles TMDB repeats from atlas's pages are left to the caller's dedupe, which every browse surface has.
///
/// atlas's `order` fingerprints the ordering a page is a slice of, and it moves when the rating provider's votes do.
/// Paging on across a change would skip whatever moved up past the pages already shown, so a changed `order`
/// restarts the read from atlas's first page, and only titles not already given are handed on — as Den Web does.
public actor AtlasFilterFeed {
    public typealias Fallback = @Sendable (DiscoverQuery, Int) async throws -> [MediaItem]

    private let query: DiscoverQuery
    private let items: [AtlasFilterItem]?
    /// The type atlas is asked for; nil asks for films and series together.
    private let mediaType: MediaType?
    private let atlas: AtlasIndex?
    private let fallback: Fallback
    private let atlasOnly: Bool
    /// How many pages atlas served before TMDB took over; nil while atlas is still answering.
    private var atlasPages: Int?
    /// The next atlas `skip`, the order the pages so far were slices of, and the titles already handed on.
    private var offset = 0
    private var order: String??
    private var given: Set<MediaIdentifier> = []

    /// `items` overrides what `query` maps to — a recipe's own form in atlas (`AtlasFilter.items(forRecipe:…)`),
    /// or nil where it has none. Left out, the items are `AtlasFilter.items(for: query)`.
    public init(query: DiscoverQuery, items: [AtlasFilterItem]?? = nil, atlas: AtlasIndex?,
                fallback: @escaping Fallback) {
        self.query = query
        self.mediaType = query.mediaType
        self.atlas = atlas
        self.fallback = fallback
        self.atlasOnly = false
        self.items = atlas == nil ? nil : (items ?? AtlasFilter.items(for: query))
        self.atlasPages = self.items == nil ? 0 : nil
    }

    /// A selection only atlas can answer — a studio, which TMDB has no form of — with films and series together.
    /// Nothing stands behind it: absence or failure is typed, while an authoritative empty answer stays empty.
    public init(allTypes items: [AtlasFilterItem], atlas: AtlasIndex?) {
        self.init(mediaType: nil, items: items, atlas: atlas)
    }

    /// An exact canonical selection that must not fall through to an unfiltered or policy-ineligible source.
    /// A restricted profile uses this even for kinds TMDB could normally express: Atlas is the authority that
    /// applies eligibility before paging, while a provider page has no evidence that makes it safe to publish.
    public init(mediaType: MediaType?, items: [AtlasFilterItem]?, atlas: AtlasIndex?) {
        self.query = DiscoverQuery()
        self.mediaType = mediaType
        self.atlas = atlas
        self.fallback = { _, _ in [] }
        self.atlasOnly = true
        self.items = atlas == nil ? nil : items
        self.atlasPages = self.items == nil ? 0 : nil
    }

    public func page(_ page: Int) async throws -> [MediaItem] {
        if atlasOnly, atlas == nil { throw AtlasFilterFeedError.atlasUnavailable }
        if atlasOnly, items == nil { throw AtlasFilterFeedError.selectionUnsupported([]) }
        if page <= 1, items != nil {
            atlasPages = nil
            offset = 0
            order = nil
            given = []
        }
        if atlasPages == nil {
            if let atlas, let items, let titles = try await atlasPage(atlas, items, page: page) { return titles }
            atlasPages = max(page - 1, 0)
        }
        // TMDB discover has no eligibility evidence, so a restricted profile's browse ends where atlas's does
        // rather than continuing on titles nobody has checked.
        if let atlas, atlas.failsClosed {
            DenLog.shared.notice(.addon, "atlas filter ended for a fail-closed profile - TMDB discover is not used")
            return []
        }
        return try await fallback(query, page - (atlasPages ?? 0))
    }

    /// Why atlas's answer is not the selection's.
    private struct Missing: Error { let kinds: [String] }

    /// atlas's next page of titles not yet given, or nil where TMDB should take over (said why in the log).
    private func atlasPage(
        _ atlas: AtlasIndex, _ items: [AtlasFilterItem], page: Int
    ) async throws -> [MediaItem]? {
        // Once per call: an order that moved again mid-restart is paged as it now stands, not chased forever.
        var restarted = false
        do {
            while true {
                var answer = try await read(atlas, items, skip: offset)
                try Task.checkCancellation()
                if !restarted, let order, answer.order != order {
                    DenLog.shared.notice(.addon, "atlas filter order moved — re-reading \(items) from the top")
                    restarted = true
                    offset = 0
                    answer = try await read(atlas, items, skip: 0)
                    try Task.checkCancellation()
                }
                order = .some(answer.order)
                offset += AtlasFilter.pageSize
                if page <= 1, answer.titles.isEmpty {
                    DenLog.shared.notice(.addon, "atlas filter has no titles for \(items) — TMDB discover takes over")
                    return nil
                }
                let fresh = answer.titles.filter { given.insert($0.identifier).inserted }
                // An empty page ends the browse; a page of titles already given (after a restart) reads on.
                if !fresh.isEmpty || answer.titles.isEmpty { return fresh }
            }
        } catch let missing as Missing {
            if atlasOnly { throw AtlasFilterFeedError.selectionUnsupported(missing.kinds) }
            DenLog.shared.warning(.addon, "atlas filter can't apply \(missing.kinds) — TMDB discover takes over")
        } catch AddonError.http(404) {
            if atlasOnly { throw AtlasFilterFeedError.atlas(.http(404)) }
            DenLog.shared.notice(.addon, "atlas has no filter routes — TMDB discover takes over")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if atlasOnly {
                throw AtlasFilterFeedError.atlas(
                    error as? AddonError ?? .transport(String(describing: error))
                )
            }
            DenLog.shared.warning(.addon, "atlas filter page \(page) failed: \(DenLog.errorClass(error)) — TMDB discover takes over")
        }
        return nil
    }

    /// One atlas page, refused (`Missing`) where atlas left a selected kind out of it.
    private func read(_ atlas: AtlasIndex, _ items: [AtlasFilterItem], skip: Int) async throws -> AtlasFilterPage {
        let answer = try await atlas.filterTitles(mediaType, items: items, skip: skip)
        let asked = Set(items.map(\.kind))
        let missing = (answer.ignored + answer.kindsUnavailable).filter(asked.contains)
        if !missing.isEmpty { throw Missing(kinds: missing) }
        return answer
    }
}
