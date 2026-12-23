import DenKit
import SwiftUI
@MainActor
@Observable
final class DetailModel {
    var state: Loadable<DetailBundle> = .loading
    /// "More like this" + the filmography rows ("More from <director>", "Created by", "Written by",
    /// "Starring <lead>"). The first is available immediately; the filmography rows enrich in afterward
    /// (best-effort).
    var relatedRows: [MediaRow] = []
    /// IMDb rating (M1-03), resolved after the bundle loads; nil → the badge shows the TMDB vote.
    var imdbRating: Double?
    /// IMDb vote count for the resolved rating — shown next to it so the score has weight.
    var imdbVotes: Int?
    /// Rotten Tomatoes critic score (0–100%) and Metacritic metascore (0–100) from OMDb — shown as
    /// secondary chips on the detail page when their sources are enabled. No vote count for either.
    var rottenTomatoes: Int?
    var metacritic: Int?
    /// OMDb awards summary ("Won 2 Oscars. 164 wins & 246 nominations."), nil when none.
    var awards: String?
    /// Called when OMDb ratings resolve, so the app can cache them for this title's poster cards.
    var onResolvedRatings: ((Ratings) -> Void)?
    /// doesthedogdie.com content warnings (CW-01), spoiler-safe + strong-consensus, resolved after the
    /// bundle loads. Empty until resolved / when no DDD key / no match.
    var contentWarnings: [ContentWarning] = []
    /// Original labels from each redistributable public classification authority. These are presentation
    /// context only; the normalized age used by Kid filtering stays in Atlas.
    var maturityRatings: [AtlasMaturityRating] = []
    /// A transient failure of the optional classification lookup. Detail stays usable and offers one Retry; an
    /// Atlas from before the title route and a title with no labels stay quiet.
    var maturityLookupFailed = false
    var maturityLookupBusy = false
    @ObservationIgnored var maturityGeneration: UInt64 = 0
    /// The title's iconic studios, in credit order and under atlas's names; the header links each to its page.
    /// Empty without atlas, with an atlas from before the studio routes, and for a title that has none.
    var studios: [AtlasStudio] = []
    /// A transient failure of the optional title→studio lookup. The usable title stays loaded while Detail offers
    /// one exact-lane Retry; 404 and a successful empty answer remain quiet authoritative absence.
    var studioLookupFailed = false
    var studioLookupBusy = false
    enum StudioRecovery { case lookup, firstPage }
    @ObservationIgnored var studioRecovery: StudioRecovery?
    @ObservationIgnored var studioGeneration: UInt64 = 0
    /// A transient failure of the optional Other Versions lane. Empty and an older Atlas's 404 stay quiet;
    /// failures retain any already-published row and expose one exact-lane Retry.
    var versionsLookupFailed = false
    var versionsLookupBusy = false
    @ObservationIgnored var versionsGeneration: UInt64 = 0
    @ObservationIgnored var versionsRetryBundle: DetailBundle?
    /// Card-caption metadata published atomically with the versions row.
    var remakes: Set<MediaIdentifier> = []
    var versionLabels: [MediaIdentifier: String] = [:]
    /// The first studio's titles, which "More from <studio>" pages through.
    @ObservationIgnored var studioFeed: AtlasFilterFeed?
    @ObservationIgnored var studioFeedPage = 0
    let id: MediaIdentifier
    private let discovery: any Discovery
    private let ratings: any RatingsProviding
    private let warningsProvider: any ContentWarningsProviding
    /// The corpus, over HTTP. Read lazily: the dataset addon resolves async after launch, so a detail opened
    /// during that must pick it up when the enrichment runs rather than capturing nil at init.
    ///
    /// "More Like This" is `/index/similar`, which fuses the plot and premise spaces with the facts, the
    /// narrative facets, the taxonomy nouls and the critique axes. The device held none of the last four,
    /// so its own ranker could only read the premise index's nearest — on The Wire that discarded Homicide:
    /// Life on the Street, which the plot index ranks tenth and the premise index 2,880th.
    let index: () -> IndexAccess
    /// What this profile disliked, and what it watched while Hide Watched is on (`TitleRelatedRows.excluded`), read
    /// lazily like the indexes so it reflects a reaction made on this very screen. "More Like This" never
    /// recommends one back. Empty ⇒ nothing is
    /// dropped, which is a cold-start library's row unchanged.
    private let excluded: () -> Set<MediaIdentifier>
    /// FP-3 `/embed` — embeds free text into the plot index's vector space through the active dataset addon.
    /// Read only when this title sits in NEITHER index (it was released after the last dataset build), where
    /// there is no row to ANN from and its own synopsis stands in for one. [] when no addon declares `embed`.
    private let embedText: @Sendable (String) async -> [Int8]
    /// den-atlas's More Like This row (`/index/similar`), which leads when an addon answers index queries.
    /// The server ranks on signals the device does not hold — the Wikidata facts, the narrative facets, the
    /// taxonomy nouls and what a work argues about — and draws candidates from BOTH vector spaces, where the
    /// on-device ranker reads the premise index's nearest and so can never admit a plot neighbour. [] ⇒ the
    /// on-device ranker answers, exactly as before.
    private let serverNeighbours: @Sendable (MediaIdentifier, Int) async -> [MediaIdentifier]
    @ObservationIgnored private var atlasFranchiseTask: Task<AtlasFranchise?, Never>?
    private var hasLoaded = false
    init(id: MediaIdentifier, discovery: any Discovery, ratings: any RatingsProviding = NoRatings(),
         warnings: any ContentWarningsProviding = NoContentWarnings(),
         index: @escaping () -> IndexAccess = { .none },
         excluded: @escaping () -> Set<MediaIdentifier> = { [] },
         embedText: @escaping @Sendable (String) async -> [Int8] = { _ in [] },
         serverNeighbours: @escaping @Sendable (MediaIdentifier, Int) async -> [MediaIdentifier] = { _, _ in [] }) {
        self.id = id
        self.discovery = discovery
        self.ratings = ratings
        self.warningsProvider = warnings
        self.index = index
        self.excluded = excluded
        self.embedText = embedText
        self.serverNeighbours = serverNeighbours
    }
    /// `opened` is closed once the title's own content is on screen, before the rows that stream in after it.
    func load(suggestionAdmit: @escaping ([MediaItem]) -> [MediaItem] = { $0 }, opened: Perf.Span? = nil) async {
        guard !hasLoaded else { return }   // re-entry (e.g. back from a cast page): keep state
        state = .loading
        let labelled = opened?.elapsed   // what the page waited on before asking: this title's labels
        do {
            let bundle = try await discovery.detail(id)
            state = .loaded(bundle)
            hasLoaded = true
            if let opened {
                let milliseconds = Perf.end(opened, "\(id.mediaType.rawValue) · labels \(labelled ?? 0)ms")
                PerformanceAudit.report(journey: .navigation, stage: .content, route: .title,
                                        durationMs: milliseconds)
            }
            // First paint: with no index to consult, "More Like This" is TMDB's recommendations (already fetched),
            // so the row is there immediately. With an index loaded the row is the index's neighbours and TMDB never
            // leads it — not even for the few hundred ms the lookup takes — so nothing is shown until they are
            // ready (`refineMoreLikeThis`, which falls back to TMDB's list if the index has none for this title).
            // The cast/director rows stream in after; none of them gate this row.
            if !bundle.related.isEmpty, index().atlas == nil {
                setMoreLikeThis(bundle.related)
            }
            // Refine "More Like This", add the cast/director rows, and load the franchise CONCURRENTLY.
            async let refined: Void = refineMoreLikeThis(bundle)
            async let enriched: Void = enrich(bundle)
            async let franchise: Void = loadCollection(bundle)
            async let studio: Void = loadStudios()
            async let maturity: Void = loadMaturityRatings()
            async let versions: Void = loadVersions(bundle)
            async let ratingsAndWarnings: Void = loadRatingsAndWarnings(bundle)
            _ = await (refined, franchise, versions)
            await loadSuggestions(admit: suggestionAdmit)
            _ = await (enriched, studio, maturity, ratingsAndWarnings)
        } catch {
            // Missing/rejected TMDB key → onboarding empty state, not a Retry that can't help. Any
            // other error (incl. 404 "not found") stays a real, retryable failure.
            state = DenErrorCopy.indicatesMissingKey(error) ? .empty : .failed(DenErrorCopy.message(for: error))
        }
    }

    /// BYOK metadata resolves together without holding up the related shelves.
    private func loadRatingsAndWarnings(_ bundle: DetailBundle) async {
        guard let imdb = bundle.imdb else {
            DenLog.shared.info(.ratings, "\(id.id.rawValue): no IMDb id from TMDB — TMDB rating only")
            return
        }
        async let warnings = warningsProvider.warnings(title: bundle.detail.title,
                                                        year: bundle.detail.year, imdb: imdb)
        if let r = await ratings.ratings(for: imdb) {
            imdbRating = r.imdb
            imdbVotes = r.imdbVotes
            rottenTomatoes = r.rottenTomatoes
            metacritic = r.metacritic
            awards = r.awards
            onResolvedRatings?(r)
            let imdbStr = r.imdb.map { "\($0)" } ?? "-"
            let rtStr = r.rottenTomatoes.map { "\($0)" } ?? "-"
            let mcStr = r.metacritic.map { "\($0)" } ?? "-"
            DenLog.shared.info(.ratings, "\(imdb.rawValue): imdb=\(imdbStr) rt=\(rtStr) mc=\(mcStr)")
        }
        if let w = await warnings {
            contentWarnings = w.confirmed()
            DenLog.shared.info(.addon, "\(imdb.rawValue): \(contentWarnings.count) content warning(s)")
        }
    }
    /// The title's curated Atlas franchise, or its TMDB movie collection when Atlas has none, inserted at the
    /// top. Atlas rows may mix films and series and are already seed-era-first and release-ordered.
    private func loadCollection(_ bundle: DetailBundle) async {
        if let franchise = await atlasFranchise() {
            let items = franchise.members.filter { $0.identifier != id && !$0.title.isEmpty }
            guard !items.isEmpty else { return }
            let row = MediaRow(id: "franchise-\(franchise.id)", title: franchise.name, items: items)
            guard !relatedRows.contains(where: { $0.id == row.id }) else { return }
            insertLeading(row)
            return
        }
        guard let collectionID = bundle.detail.collectionID,
              let result = try? await discovery.collection(id: collectionID) else { return }
        let items = result.items.filter { $0.identifier != id && !$0.title.isEmpty }
        guard !items.isEmpty else { return }
        let row = MediaRow(id: "collection-\(collectionID)", title: result.name, items: items)
        guard !relatedRows.contains(where: { $0.id == row.id }) else { return }
        DenLog.shared.info(.tmdb, "franchise \(collectionID) '\(result.name)': \(items.count) other films")
        insertLeading(row)
    }
    /// Below whichever rows ranked above it (`leadingRank`) are already here, and above the rest.
    func insertLeading(_ row: MediaRow) {
        let rank = Self.leadingRank(row.id) ?? .max
        let slot = relatedRows.firstIndex { Self.leadingRank($0.id).map { $0 > rank } ?? true }
        relatedRows.insert(row, at: slot ?? relatedRows.count)
    }
    nonisolated static let neighbourDepth = 40
    /// How deep into the index the shelf keeps paging before it calls the list finished. Brute-force kNN scans the
    /// whole index per page, and titles this far down are barely related; nobody scrolls to the end of 1,000.
    nonisolated static let maxNeighbourDepth = 1000

    /// Where the tail of "More Like This" has got to. The row is the index's neighbours, nearest first and ever deeper;
    /// only once the index has nothing more do TMDB's recommendations follow, as padding at the end. Where the index
    /// gives this title no neighbours at all, the row is TMDB's alone. Not observed: it only steers the pager.
    struct MoreLikeThisTail {
        /// The index produced neighbours for this title, so it leads the row and TMDB only pads its end.
        var indexBacked = false
        var depth = 2 * DetailModel.neighbourDepth   // the first shelf already took the top `neighbourDepth`
        var rankedCount = 0                    // how many the last depth found, to see the index run out
        var indexDone = false
        /// TMDB's next recommendation page. Page 1 is the bundle's own list: the whole row when the index has
        /// nothing, and the first padding after the index otherwise.
        var tmdbPage = 2
        var tmdbDone = false
        var served: Set<MediaIdentifier> = []  // everything this pager has looked at, shown or not
        var collectionMembers: Set<MediaIdentifier>?
        /// True only when the same Atlas supplied a curated franchise and this is its server-ranked MLT row.
        var atlasExcludedFranchise = false
    }
    @ObservationIgnored private(set) var tail = MoreLikeThisTail()

    /// Every More Like This card actually handed to its row, including appended pages. `PosterRow` owns its
    /// appended cards as view state, so the model keeps this small identity set to coordinate the independently
    /// paged fan-picks row without moving either row's presentation state into the model.
    @ObservationIgnored var moreLikeThisShown: Set<MediaIdentifier> = []

    @ObservationIgnored var suggestionTail = SuggestionTail()

    /// The rest of "More Like This", a page at a time, for as long as there is anything to show. `rawPage` is TMDB's
    /// recommendations (page n, unfiltered, empty past the end) and `admit` is a page's visibility gate; they are
    /// separate so a page the gate empties is told apart from the end of the list. The page number PosterRow passes
    /// is ignored: the pager keeps its own cursor and never repeats a title.
    func moreLikeThisPager(rawPage: @escaping (Int) async throws -> [MediaItem],
                           admit: @escaping ([MediaItem]) -> [MediaItem]) -> (Int) async throws -> [MediaItem] {
        { [weak self] _ in try await self?.nextMoreLikeThis(rawPage: rawPage, admit: admit) ?? [] }
    }

    /// The next page of "More Like This": the index's next-nearest neighbours while it has any, then TMDB's
    /// recommendations. Empty only when there is nothing more to show.
    func nextMoreLikeThis(rawPage: (Int) async throws -> [MediaItem],
                          admit: ([MediaItem]) -> [MediaItem]) async throws -> [MediaItem] {
        guard case .loaded(let bundle) = state else { return [] }
        var shown = tail.served
        for row in relatedRows where row.id == "more-like-this" {
            for item in row.items { shown.insert(item.identifier) }
        }
        let members = await franchiseMembers(of: bundle)
        let excluded = excluded()
        // The franchise has its own row, and what the viewer rejected is never recommended back.
        let keep: ([MediaItem]) -> [MediaItem] = { [id] items in
            TitleRelatedRows.moreLikeThis(items, title: id, franchise: members, excluded: excluded)
        }
        // The index first, then TMDB once the index has nothing more.
        let indexKeep: ([MediaItem]) -> [MediaItem] = tail.atlasExcludedFranchise
            ? { [id] items in TitleRelatedRows.moreLikeThis(items, title: id, franchise: [], excluded: excluded) }
            : keep
        if let page = await nextIndexPage(bundle, shown: &shown, keep: indexKeep, admit: admit) { return page }
        return try await nextTMDBPage(bundle, shown: &shown, keep: keep, rawPage: rawPage, admit: admit)
    }

    /// The index's next-nearest neighbours: nearest first, then ever deeper. nil once it has none left to give.
    private func nextIndexPage(_ bundle: DetailBundle, shown: inout Set<MediaIdentifier>,
                               keep: ([MediaItem]) -> [MediaItem],
                               admit: ([MediaItem]) -> [MediaItem]) async -> [MediaItem]? {
        while tail.indexBacked, !tail.indexDone, tail.depth <= Self.maxNeighbourDepth {
            let depth = tail.depth
            tail.depth += Self.neighbourDepth
            let ranked = await rankedNeighbours(depth: depth)
            let grew = ranked.count > tail.rankedCount
            tail.rankedCount = ranked.count
            let chunk = Array(ranked.filter { !shown.contains($0) && !tail.served.contains($0) }
                .prefix(Self.neighbourDepth))
            guard !chunk.isEmpty else {
                // Nothing new and the list stopped growing: atlas has no more neighbours of this title.
                if !grew { tail.indexDone = true }
                continue
            }
            tail.served.formUnion(chunk)
            shown.formUnion(chunk)
            let items = keep(await discovery.items(for: chunk, limit: chunk.count))
            // No local rerank. The row arrives in atlas's order, which is the order it ranked on signals
            // the device does not hold; reordering it here by label overlap would be a worse ranking
            // applied on top of a better one.
            // Fan picks can page while this hydration is suspended. Recheck its served set after the await;
            // whichever row finishes first owns an id and the other one drops it.
            let visible = admit(items).filter { !suggestionTail.served.contains($0.identifier) }
            if !visible.isEmpty {
                moreLikeThisShown.formUnion(visible.map(\.identifier))
                return visible
            }
        }
        return nil
    }

    /// TMDB's recommendations, padding the end of the row — or all of it, where the index never had anything. A page
    /// the gate empties is skipped, not taken for the end.
    private func nextTMDBPage(_ bundle: DetailBundle, shown: inout Set<MediaIdentifier>,
                              keep: ([MediaItem]) -> [MediaItem],
                              rawPage: (Int) async throws -> [MediaItem],
                              admit: ([MediaItem]) -> [MediaItem]) async throws -> [MediaItem] {
        while !tail.tmdbDone {
            let page = tail.tmdbPage
            let raw: [MediaItem]
            if page == 1 { raw = bundle.related } else {
                do { raw = try await rawPage(page) } catch {
                    DenLog.shared.notice(.tmdb, "more like this: recommendations page \(page) failed (\(error))")
                    // Keep this exact cursor pending and let PosterRow retain the visible reason + Retry.
                    // Advancing or marking done here would turn a transient provider error into permanent EOF.
                    throw error
                }
            }
            tail.tmdbPage += 1
            if raw.isEmpty || page >= 20 { tail.tmdbDone = true }
            tail.served.formUnion(raw.map(\.identifier))
            let fresh = admit(keep(raw)).filter {
                !suggestionTail.served.contains($0.identifier) && shown.insert($0.identifier).inserted
            }
            if !fresh.isEmpty {
                moreLikeThisShown.formUnion(fresh.map(\.identifier))
                return fresh
            }
        }
        return []
    }

    /// The franchise's other members, which have their own row and so are not repeated in More Like This.
    func franchiseMembers(of bundle: DetailBundle) async -> Set<MediaIdentifier> {
        if let known = tail.collectionMembers { return known }
        var members: Set<MediaIdentifier> = []
        if let franchise = await atlasFranchise() {
            members = Set(franchise.members.map(\.identifier))
        } else if let collectionID = bundle.detail.collectionID,
           let collection = try? await discovery.collection(id: collectionID) {
            members = Set(collection.items.map(\.identifier))
        }
        tail.collectionMembers = members
        return members
    }

    /// One in-flight lookup shared by the franchise row, MLT and studio tasks started together in `load`.
    private func atlasFranchise() async -> AtlasFranchise? {
        if let atlasFranchiseTask { return await atlasFranchiseTask.value }
        guard let atlas = index().atlas else { return nil }
        let task = Task { await atlas.franchise(for: id) }
        atlasFranchiseTask = task
        return await task.value
    }

    /// "More Like This" is atlas's: the on-device index's neighbours of this title lead, nearest first and paged on
    /// for as long as the index has any (`nextMoreLikeThis`); TMDB's recommendations are only padding after them, and
    /// the whole row where the index gives this title no neighbours (no atlas, or the title is outside its
    /// corpus). The two are never interleaved: the index's tighter, on-tone shelves are
    /// the reason the row exists, and mixing in TMDB's popularity-driven drift at the front would dilute them.
    ///
    /// TMDB's list is on screen already when there is no index to wait for, so this only ever improves the row.
    private func refineMoreLikeThis(_ bundle: DetailBundle) async {
        let neighbourIDs = await rankedNeighbours(depth: Self.neighbourDepth)

        // Hydrate every neighbour: `items(for:)` defaults to 8, which left the row contributing eight titles
        // however many it found (the same cap that once made every tag row eight posters deep).
        let hydrated = neighbourIDs.isEmpty ? []
            : await discovery.items(for: neighbourIDs, limit: neighbourIDs.count)
        // Franchise members get their OWN row (loadCollection, above) — subtract them so sequels (which share
        // premise tags) don't appear twice on the same screen.
        let curated = await atlasFranchise()
        tail.atlasExcludedFranchise = curated != nil && !neighbourIDs.isEmpty
        var members: Set<MediaIdentifier> = []
        if !tail.atlasExcludedFranchise { members = await franchiseMembers(of: bundle) }
        // Drop what `excluded` names (disliked; watched while Hide Watched is on). Atlas's similarity order stands.
        let related = TitleRelatedRows.moreLikeThis(hydrated, title: id, franchise: members, excluded: excluded())
        tail.served.formUnion(neighbourIDs)
        if related.isEmpty {
            // atlas has no neighbours for this title: TMDB's recommendations are the row, as before. They are
            // what `bundle.related` is, and the pager carries on from its page 2.
            tail.indexBacked = false
            tail.tmdbPage = 2
            guard !bundle.related.isEmpty else { return }
            setMoreLikeThis(bundle.related)
            return
        }
        tail.indexBacked = true
        tail.tmdbPage = 1            // once atlas runs out, TMDB pads from its first page
        setMoreLikeThis(related)
    }

    /// Put the "More Like This" row in place, below the franchise and Other versions, or over the row already there.
    private func setMoreLikeThis(_ items: [MediaItem]) {
        let row = MediaRow(id: "more-like-this", heading: .fixed("shelf.more_like_this", "More Like This"),
                           items: items.filter { $0.identifier != id })
        moreLikeThisShown.formUnion(row.items.map(\.identifier))
        if let i = relatedRows.firstIndex(where: { $0.id == "more-like-this" }) {
            relatedRows[i] = row
        } else {
            insertLeading(row)
        }
    }

    /// atlas's neighbours of this title, nearest first, up to `depth` (`/index/similar`, which fuses the plot
    /// and premise spaces with the facts, the narrative facets, the taxonomy nouns and the critique axes).
    ///
    /// Empty when no addon answers index queries, when atlas cannot be reached, and for a title outside atlas's
    /// corpus. The row is then TMDB's recommendations alone (`refineMoreLikeThis`) — the rule Den Web and
    /// iPhone/iPad follow too (`MoreLikeThisPage`), so one title has one More Like This on every screen. A title
    /// atlas has never seen is not searched for by its synopsis: no other client does that, and it gave this
    /// screen a row of its own.
    private func rankedNeighbours(depth: Int) async -> [MediaIdentifier] {
        await serverNeighbours(id, depth)
    }

    /// Filmography rows (`TitleRelatedRows.personRows`) — fetched in PARALLEL and streamed in as each resolves, but
    /// always placed in that order, so the page does not reshuffle with network timing. A failed or empty fetch omits
    /// that row.
    private func enrich(_ bundle: DetailBundle) async {
        let requests = TitleRelatedRows.personRows(credits: bundle.credits, creators: bundle.detail.creators)
        let order = requests.map(\.rowID)
        let selfID = id
        // Stream each row in as its filmography resolves — the first cast/director row shows as soon as one
        // person responds, instead of waiting for all of them.
        await streamConcurrent(requests) { [discovery] req -> MediaRow? in
            guard let films = try? await discovery.person(req.personID).filmography else { return nil }
            // The filmography keeps a title once per department, so a person who acted in and produced the
            // same work lists it twice here — and a row's identifiers must be unique.
            let items = films.map(\.item).filter { $0.identifier != selfID }.uniqued(by: \.identifier)
            guard !items.isEmpty else { return nil }
            // The filmography is one complete fetch (no TMDB paging), already fame-ranked + cameo-filtered, and the
            // row is a recycling collection view: give it the whole body of work rather than a slice of it.
            return MediaRow(id: req.rowID, heading: req.heading, items: items)
        } onEach: { row in
            // Before the first person row ranked after this one; the franchise and "More Like This" rows are
            // not in `order` and stay above.
            let rank = order.firstIndex(of: row.id) ?? order.count
            let slot = relatedRows.firstIndex { (order.firstIndex(of: $0.id) ?? -1) > rank } ?? relatedRows.count
            relatedRows.insert(row, at: slot)
        }
    }
}
