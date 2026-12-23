import Foundation

/// The two non-error outcomes of Atlas's optional title-studio route. An older Atlas reports 404, which is a
/// supported absence rather than an authoritative statement that a known title has no curated studios.
public enum AtlasStudiosOutcome: Sendable, Equatable {
    case unsupported
    case available([AtlasStudio])
}

/// A presentation-facing Atlas request failed. Low-level callers retain the exact `AddonError`; discovery UI
/// uses this wrapper so it can name the dependency consistently without mistaking it for an arbitrary add-on.
public enum AtlasPresentationError: Error, Sendable, Equatable {
    case unavailable
}

/// The dataset index, over HTTP, from the service that built it.
///
/// This is the app's whole view of the corpus. It replaces the four blobs a device used to sync — the plot
/// index, the premise index, the facet table and the poster sidecar — with calls to den-atlas, which already
/// answers every one of those questions, and answers them over the WHOLE corpus rather than the 37 k subset
/// a device could hold.
///
/// Two things it buys beyond the deletion:
///
/// - **Rows run deep.** `titles(withSubgenre:)` on device read a bucket the sync had truncated; `/index/row`
///   pages a row that runs to thousands and says how many there are, so a tag row scrolls instead of ending.
/// - **A row arrives as cards.** The response carries title, year, genre ids, primary genre and IMDb id. The
///   poster it no longer carries (the published store dropped it, #118) is filled in by the `artwork` step the
///   app supplies, for every row and filter page alike.
///
/// **What it costs**, stated rather than discovered: with atlas unreachable, every question here answers
/// empty. The subgenre and mood rows, facet search, semantic search, More Like This and the primary genre go
/// with it. The genre/decade/country rows ask atlas's filter first and fall back to TMDB discover
/// (`AtlasFilterFeed`); the curated spine, title search, Detail, the library and playback are all TMDB- or
/// addon-backed and unaffected.
///
/// Memoised for the life of the actor, not on disk: the taxonomy and a title's labels do not change between
/// publishes, and a launch that asks twice should pay once. Rows are not memoised — they page.
public actor AtlasIndex {
    /// Fills in what a card arrived without, in order. The published store carries no posters (#118), so a row
    /// or filter page is passed through this before anyone sees it; every surface drawing one gets the same.
    public typealias Artwork = @Sendable ([MediaItem]) async -> [MediaItem]

    private let client: AddonClient
    private let artwork: Artwork?
    private let diagnostics: DenLog
    private var taxonomyMemo: (subgenres: [String], moods: [String])?
    private var labelMemo: [MediaIdentifier: IndexRecord] = [:]
    /// Titles asked about and answered `null`: without this a corpus miss is re-asked on every screen, and
    /// a library of titles the corpus does not describe would re-POST the whole list each time.
    private var labelMisses: Set<MediaIdentifier> = []
    /// A franchise row is filtered by the policy it was asked under, so it is remembered under that policy: a
    /// profile switch must not replay one profile's members to another.
    private struct FranchiseKey: Hashable {
        let title: MediaIdentifier
        let policy: String
    }
    private var franchiseMemo: [FranchiseKey: AtlasFranchise] = [:]
    private var franchiseMisses: Set<FranchiseKey> = []

    public init(client: AddonClient, artwork: Artwork? = nil, diagnostics: DenLog = .shared) {
        self.client = client
        self.artwork = artwork
        self.diagnostics = diagnostics
    }

    public init(httpClient: any HTTPClient, baseURL: URL, artwork: Artwork? = nil,
                policy: AtlasPolicyScope? = nil, diagnostics: DenLog = .shared) {
        self.client = AddonClientFactory(http: httpClient, policy: policy).index(base: baseURL)
        self.artwork = artwork
        self.diagnostics = diagnostics
    }

    /// Whether the active profile refuses unrated titles. A caller with another source behind atlas (TMDB discover)
    /// must not fall back to it then: that source has no eligibility evidence.
    public nonisolated var failsClosed: Bool { client.policy.failsClosed }

    /// The policy as of now, for a caller that keys its own cache on it.
    public nonisolated var policyIdentity: String { client.policy.cacheIdentity }

    /// Pass incomplete cards through `artwork`. Some Atlas routes return an identity plus artwork but no title;
    /// treating those as drawable leaked placeholders such as `Series #42245` into every client surface.
    private func drawable(_ cards: [MediaItem]) async -> [MediaItem] {
        guard let artwork, cards.contains(where: { $0.posterPath == nil || $0.title.isEmpty }) else { return cards }
        return await artwork(cards)
    }

    /// The subgenre and mood vocabularies, in the service's order. `([], [])` when atlas cannot be reached —
    /// the browse catalogue then has no label rows, which is the honest answer, not an empty row per label.
    public func taxonomy() async -> (subgenres: [String], moods: [String]) {
        if let taxonomyMemo { return taxonomyMemo }
        do {
            let answer = try await client.taxonomy()
            let taxonomy = (answer.subgenres, answer.moods)
            taxonomyMemo = taxonomy
            return taxonomy
        } catch {
            DenLog.shared.warning(.addon, "atlas taxonomy failed: \(DenLog.errorClass(error))")
            return ([], [])
        }
    }

    /// One page of a browse row, as drawable cards, plus how many the whole row holds.
    ///
    /// `constraints` are the axes atlas understands together: `subgenre`/`mood` from the labels, and the plot
    /// facets (`ending`, `tone`, `chronology`, `timespan`, …). An empty page with a non-zero total means the
    /// caller paged past the end.
    public func row(_ mediaType: MediaType, constraints: [(String, String)],
                    skip: Int = 0, limit: Int = 24) async -> (titles: [MediaItem], total: Int) {
        do {
            return try await rowThrowing(mediaType, constraints: constraints, skip: skip, limit: limit)
        } catch {
            DenLog.shared.warning(.addon, "atlas row \(constraints) failed: \(DenLog.errorClass(error))")
            return ([], 0)
        }
    }

    /// Throwing counterpart used by paged UI surfaces that must retain their cursor and expose Retry on failure.
    public func rowThrowing(_ mediaType: MediaType, constraints: [(String, String)],
                            skip: Int = 0, limit: Int = 24) async throws
        -> (titles: [MediaItem], total: Int) {
        let page = try await client.indexRow(mediaType, constraints: constraints, skip: skip, limit: limit)
        return (await drawable(page.titles), page.total)
    }

    /// One drawable page of a title's fan picks. This throws so callers can distinguish a real empty answer
    /// from an unreachable atlas; the title page hides either, while Home falls back only for the latter.
    public func suggestions(for identifier: MediaIdentifier, skip: Int = 0,
                            limit: Int = 20) async throws -> AtlasSuggestionPage {
        let page = try await client.suggestions(for: identifier, skip: skip, limit: limit)
        return AtlasSuggestionPage(titles: await drawable(page.titles), nextSkip: page.nextSkip, total: page.total)
    }

    /// One drawable page of Atlas's mixed-type narrative neighbours for a title.
    public func similar(to identifier: MediaIdentifier, skip: Int = 0,
                        limit: Int = 20) async throws -> (titles: [MediaItem], total: Int) {
        let page = try await client.similar(identifier, skip: skip, limit: limit)
        return (await drawable(page.ids.map {
            MediaItem(identifier: $0, title: "", overview: "", posterPath: nil,
                      backdropPath: nil, voteAverage: 0, releaseDate: nil, genreIDs: [])
        }), page.total)
    }

    /// Fan picks pooled by atlas over the library seeds. Cards are hydrated by Home's discovery provider after
    /// this call because the POST intentionally returns typed ids, not the GET route's cards.
    public func pooledSuggestions(seeds: [MediaIdentifier], excluding: Set<MediaIdentifier> = [],
                                  limit: Int = 20) async throws -> [MediaIdentifier] {
        try await client.pooledSuggestions(seeds: seeds, excluding: excluding, limit: limit)
    }

    /// One page of the titles carrying a filter selection (`/index/filter/…/titles.json`).
    ///
    /// Throws, unlike `row`: its callers have somewhere else to go (`AtlasFilterFeed` falls back to TMDB
    /// discover), and an empty answer would hide the failure they need to act on.
    public func filterTitles(_ mediaType: MediaType?, items: [AtlasFilterItem], skip: Int = 0,
                             limit: Int = AtlasFilter.pageSize) async throws -> AtlasFilterPage {
        let page = try await client.filterTitles(mediaType, items: items, skip: skip, limit: limit)
        return AtlasFilterPage(titles: await drawable(page.titles), total: page.total, order: page.order,
                               ignored: page.ignored, kindsUnavailable: page.kindsUnavailable)
    }

    /// A title's iconic studios, in credit order. Empty when it has none, and when atlas cannot say: an atlas from
    /// before the studio routes 404s, and the detail header then shows what it always did.
    public func studios(for identifier: MediaIdentifier) async -> [AtlasStudio] {
        do {
            return try await studiosThrowing(for: identifier)
        } catch {
            DenLog.shared.warning(.addon, "atlas studios for \(identifier) failed: \(DenLog.errorClass(error))")
            return []
        }
    }

    /// Detail presentation needs to distinguish a real empty/unsupported answer from a transient transport failure.
    /// A 404 remains a supported old-Atlas absence; every other failure is preserved for its visible Retry lane.
    public func studiosThrowing(for identifier: MediaIdentifier) async throws -> [AtlasStudio] {
        switch try await studioLookup(for: identifier) {
        case .unsupported: return []
        case .available(let studios): return studios
        }
    }

    /// Typed title-detail lookup: callers that present recovery can distinguish old-route absence from an
    /// authoritative empty list while every transport/server failure still throws.
    public func studioLookup(for identifier: MediaIdentifier) async throws -> AtlasStudiosOutcome {
        do {
            return .available(try await client.titleStudios(identifier))
        } catch AddonError.http(404) {
            DenLog.shared.notice(.addon, "atlas has no studio routes")
            return .unsupported
        }
    }

    /// Official per-authority labels for a title detail page. The answer is presentation-only: discovery
    /// filtering uses Atlas's validated `minimumAge` column on the server, never a client-side recomputation.
    public func maturity(for identifier: MediaIdentifier) async -> AtlasTitleMaturity {
        do {
            return try await client.titleMaturity(identifier)
        } catch AddonError.http(404) {
            diagnostics.notice(.addon, "atlas maturity: route_unsupported")
        } catch {
            diagnostics.warning(.addon, "atlas maturity: request_failed")
        }
        return AtlasTitleMaturity(minimumAge: nil, ratings: [])
    }

    /// Typed counterpart of `maturity(for:)` for a screen that can present and retry a failure: a 404 (an Atlas
    /// from before the title route) is quiet absence; every other failure throws.
    public func maturityLookup(for identifier: MediaIdentifier) async throws -> AtlasMaturityOutcome {
        do {
            return .available(try await client.titleMaturity(identifier))
        } catch AddonError.http(404) {
            diagnostics.notice(.addon, "atlas maturity: route_unsupported")
            return .unsupported
        }
    }

    /// The evidence a content-policy decision rests on: atlas's answer for this title, or nil when atlas could not
    /// give one (unreachable, an atlas from before the title route, a malformed answer). nil is not "unrated" -
    /// callers under an age-restricted policy refuse on it. Unlike `maturity(for:)` it never turns a failure into
    /// an unknown rating.
    public func maturityEvidence(for identifier: MediaIdentifier) async -> AtlasTitleMaturity? {
        do {
            return try await client.titleMaturity(identifier)
        } catch {
            diagnostics.warning(.addon, "atlas maturity evidence: unavailable")
            return nil
        }
    }

    /// Fuzzy title-name search over atlas's own title catalogue (`den-titles`), already filtered by the active
    /// profile's policy and audience before atlas pages it. Ids only; the caller draws them.
    public func titleSearch(_ query: String) async -> [MediaIdentifier] {
        do {
            return try await titleSearchThrowing(query)
        } catch {
            DenLog.shared.warning(.addon, "atlas title search failed: \(DenLog.errorClass(error))")
            return []
        }
    }

    /// Throwing title search for policy-restricted callers. An empty array is an authoritative no-match answer;
    /// transport, server and malformed-response failures remain failures so the UI cannot call an outage empty.
    public func titleSearchThrowing(_ query: String) async throws -> [MediaIdentifier] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        var found: [MediaIdentifier] = []
        for type in [MediaType.movie, .tv] {
            let items = try await client.searchCatalog(type: type, id: Self.titleCatalogID, query: text)
            found += items.compactMap { $0.moviedbID.map { MediaIdentifier($0, type) } }
        }
        return found
    }

    /// The id of atlas's fuzzy title catalogue (`titles::CATALOG_ID`).
    static let titleCatalogID = "den-titles"

    /// A title's other versions, as drawable cards in atlas's order. Empty when it has none, and when atlas cannot
    /// say: an atlas from before 0.76.0 404s the route, and the detail page then has no versions row.
    public func versions(for identifier: MediaIdentifier) async -> [AtlasVersion] {
        do {
            return try await versionsThrowing(for: identifier)
        } catch {
            DenLog.shared.warning(.addon, "atlas versions for \(identifier) failed: \(DenLog.errorClass(error))")
            return []
        }
    }

    /// Throwing counterpart used by a screen that can present and retry a transient lane failure.
    public func versionsThrowing(for identifier: MediaIdentifier) async throws -> [AtlasVersion] {
        let versions: [AtlasVersion]
        do {
            versions = try await client.titleVersions(identifier)
        } catch AddonError.http(404) {
            DenLog.shared.notice(.addon, "atlas has no versions route")
            return []
        }
        let byID = Dictionary(versions.map { ($0.item.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        return await drawable(versions.map(\.item)).compactMap { item in
            byID[item.identifier].map { AtlasVersion(item: item, kind: $0.kind, label: $0.label) }
        }
    }

    /// A title's curated primary franchise. `nil` is memoised as deliberately as a hit: an old atlas/store and
    /// an ungrouped title should fall back to TMDB once, not retry the same absent route for every detail task.
    public func franchise(for identifier: MediaIdentifier) async -> AtlasFranchise? {
        do {
            return try await franchiseThrowing(for: identifier)
        } catch {
            DenLog.shared.warning(.addon, "atlas franchise for \(identifier) failed: \(DenLog.errorClass(error))")
            return nil
        }
    }

    /// Throwing counterpart used by Detail so a transient failure does not masquerade as an ungrouped title.
    public func franchiseThrowing(for identifier: MediaIdentifier) async throws -> AtlasFranchise? {
        let key = FranchiseKey(title: identifier, policy: policyIdentity)
        if let franchise = franchiseMemo[key] { return franchise }
        if franchiseMisses.contains(key) { return nil }
        do {
            guard let answer = try await client.franchise(identifier) else {
                franchiseMisses.insert(key)
                return nil
            }
            let franchise = AtlasFranchise(id: answer.id, name: answer.name,
                                            members: await drawable(answer.members))
            franchiseMemo[key] = franchise
            return franchise
        } catch AddonError.http(404) {
            DenLog.shared.notice(.addon, "atlas has no franchise routes")
            franchiseMisses.insert(key)
            return nil
        }
    }

    /// Semantic search, as drawable cards, best first. Empty when atlas cannot be reached — search then
    /// falls back to TMDB, which is what it did when no addon declared `embed`.
    public func query(_ text: String) async -> [MediaItem] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        do {
            return try await client.indexQuery(text)
        } catch {
            DenLog.shared.warning(.addon, "atlas query failed: \(DenLog.errorClass(error))")
            return []
        }
    }

    /// Semantic search with atlas's reading of the words, which routes the query (`SearchLane`). `limit` is the
    /// facet lane's depth, so every title that lane can hold has its facet verdict. nil when atlas cannot be
    /// reached: search then takes the general lanes on the whole query.
    public func queryAnswer(_ text: String, limit: Int = AtlasIndex.facetLaneDepth) async -> AtlasQueryAnswer? {
        do {
            return try await queryAnswerThrowing(text, limit: limit)
        } catch {
            DenLog.shared.warning(.addon, "atlas query failed: \(DenLog.errorClass(error))")
            return nil
        }
    }

    /// Throwing query interpretation for a caller whose only policy-safe search source is Atlas.
    public func queryAnswerThrowing(_ text: String, limit: Int = AtlasIndex.facetLaneDepth) async throws
        -> AtlasQueryAnswer? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return try await client.indexQueryAnswer(text, limit: limit)
    }

    /// How many titles `/index/facets.json` answers with (den-atlas `FACET_LIMIT`).
    public static let facetLaneDepth = 50

    /// The attribute-search lane's titles, in rank order. Empty when atlas cannot be reached — the query
    /// then runs the ordinary title + TMDB + semantic lanes.
    public func facets(_ text: String) async -> [MediaIdentifier] {
        do {
            return try await facetsThrowing(text)
        } catch {
            DenLog.shared.warning(.addon, "atlas facets failed: \(DenLog.errorClass(error))")
            return []
        }
    }

    /// Throwing facet lookup for policy-restricted search. Empty means Atlas found no matching titles.
    public func facetsThrowing(_ text: String) async throws -> [MediaIdentifier] {
        try await client.indexFacets(text)
    }

    /// The taxonomy labels for a set of titles, memoised. Only the ids not already answered are asked for,
    /// and they go up in batches of `labelBatch` — atlas refuses a larger POST, and a library can exceed it.
    ///
    /// A title the corpus does not describe is absent from the result AND remembered as a miss, so a screen
    /// that asks again does not re-POST it.
    public func labels(for identifiers: [MediaIdentifier]) async -> [MediaIdentifier: IndexRecord] {
        let unknown = identifiers.filter { labelMemo[$0] == nil && !labelMisses.contains($0) }
        for batch in stride(from: 0, to: unknown.count, by: Self.labelBatch) {
            let slice = Array(unknown[batch..<min(batch + Self.labelBatch, unknown.count)])
            do {
                let answered = try await client.indexLabels(for: slice)
                labelMemo.merge(answered) { _, new in new }
                labelMisses.formUnion(slice.filter { answered[$0] == nil })
            } catch {
                DenLog.shared.warning(.addon, "atlas labels failed: \(DenLog.errorClass(error))")
                // Not recorded as misses: a transport failure says nothing about whether the corpus
                // describes these titles, and remembering it as "no" would outlive the outage.
                break
            }
        }
        return identifiers.reduce(into: [:]) { out, identifier in out[identifier] = labelMemo[identifier] }
    }

    /// One title's labels — the same memo, so a Detail screen that asks costs nothing after the row that
    /// showed it already did.
    public func labels(for identifier: MediaIdentifier) async -> IndexRecord? {
        await labels(for: [identifier])[identifier]
    }

    /// Everything answered so far, for the SYNCHRONOUS readers. A poster's genre check runs during layout
    /// and cannot await, so the app holds this snapshot and reads it directly; a title not in it falls to
    /// the IDF heuristic, which is what a title outside the on-device index did too.
    public func snapshot() -> [MediaIdentifier: IndexRecord] { labelMemo }

    /// The most titles `POST /index/labels` accepts in one request (den-atlas `MAX_TITLES`).
    static let labelBatch = 500
}
