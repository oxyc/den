import DenKit
import SwiftUI

struct ServiceChannelAddonRow {
    let type: MediaType
    let sourceTitle: String
    let row: AddonCatalogRow
}

/// Pages a chart into the stable TMDB row it improves. A duplicate-only transition page is skipped so the
/// row does not mistake it for the end of the complete catalog.
@MainActor
final class ServiceChannelRowPager {
    private let loadMore: (@Sendable (Int) async throws -> [MediaItem])?
    private let fallback: ((Int) async throws -> [MediaItem])?
    private var seen: Set<MediaIdentifier>
    private var primaryPage = 2
    private var fallbackPage = 1
    private var usingPrimary: Bool
    private var previousPrimaryIDs: [MediaIdentifier]
    private var cached: [Int: [MediaItem]]

    init(addon: AddonCatalogRow, fallback: ((Int) async throws -> [MediaItem])? = nil) {
        loadMore = addon.loadMore
        self.fallback = fallback
        var firstSeen: Set<MediaIdentifier> = []
        let first = addon.items.filter { firstSeen.insert($0.identifier).inserted }
        seen = firstSeen
        usingPrimary = addon.loadMore != nil
        previousPrimaryIDs = []
        cached = [1: first]
    }

    func load(_ requestedPage: Int) async throws -> [MediaItem] {
        if let answer = cached[requestedPage] { return answer }
        while usingPrimary, let loadMore {
            let raw: [MediaItem]
            do {
                raw = try await loadMore(primaryPage)
                primaryPage += 1
            } catch {
                try recoverFromPrimaryFailure(error)
                break
            }
            guard !raw.isEmpty else {
                usingPrimary = false
                break
            }
            let ids = raw.map(\.identifier)
            let unique = takeNew(raw)
            if !unique.isEmpty {
                previousPrimaryIDs = ids
                cached[requestedPage] = unique
                return unique
            }
            // A provider that clamps `skip` at its last window repeats that window forever. A different
            // duplicate-only overlap can still be followed by new items, so keep paging until it repeats.
            guard ids != previousPrimaryIDs else {
                usingPrimary = false
                break
            }
            previousPrimaryIDs = ids
        }
        guard let fallback else {
            cached[requestedPage] = []
            return []
        }
        while true {
            let raw = try await fallback(fallbackPage)
            fallbackPage += 1
            guard !raw.isEmpty else {
                cached[requestedPage] = []
                return []
            }
            let unique = takeNew(raw)
            if !unique.isEmpty {
                cached[requestedPage] = unique
                return unique
            }
        }
    }

    private func takeNew(_ items: [MediaItem]) -> [MediaItem] {
        items.filter { seen.insert($0.identifier).inserted }
    }

    private func recoverFromPrimaryFailure(_ error: Error) throws {
        if error is CancellationError { throw error }
        // The complete fallback remains available when an optional chart continuation fails. An addon-only row
        // has no complete source to replace it, so preserve its cursor and surface the failure to PosterRow.
        guard fallback != nil else { throw error }
        usingPrimary = false
    }
}

@MainActor
enum ServiceChannelRowPlan {
    /// The filter a service page actually applies. A service that carries one media type has nothing to filter, so
    /// it shows what it carries whatever an earlier choice was, and its page offers no control.
    static func effectiveFilter(_ filter: MediaTypeFilter, carried: Set<MediaType>) -> MediaTypeFilter {
        MediaTypeFilter.hasChoices(Array(carried)) ? filter : .all
    }

    /// The media types whose rows are built and fetched: the excluded type is never requested.
    static func mediaTypes(carried: Set<MediaType>, filter: MediaTypeFilter) -> Set<MediaType> {
        let applied = effectiveFilter(filter, carried: carried)
        return carried.filter { applied.includes($0) }
    }

    /// Under a Movies or Series filter the page already names the type, so a row's own trailing "Movies" or
    /// "Series" ("Most Popular Movies", "Korean Series") is dropped rather than repeated on every shelf.
    static func title(_ title: String, under filter: MediaTypeFilter) -> String {
        guard filter != .all else { return title }
        let suffix = " \(filter.rawValue)"
        guard title.hasSuffix(suffix), title.count > suffix.count else { return title }
        return String(title.dropLast(suffix.count))
    }

    /// The rows for one filter setting once the optional addon answers are in, or nil when this load was cancelled
    /// while they were pending. A page that has moved on to another type must not publish this one's rows, so the
    /// caller publishes only a non-nil answer.
    static func settled(base: [BrowseRowDef], types: Set<MediaType>, serviceID: Int,
                        addons: (Set<MediaType>) async -> [ServiceChannelAddonRow])
        async -> (rows: [BrowseRowDef], hasAddonRows: Bool)? {
        let answers = await addons(types)
        guard !Task.isCancelled else { return nil }
        return (settle(base: base, addons: answers, serviceID: serviceID), !answers.isEmpty)
    }

    /// Settle once after optional addon answers are known. TMDB ids and headings stay fixed in place; successful
    /// addon-only rows land after the whole-catalog head and before its deep category feed.
    static func settle(base: [BrowseRowDef], addons: [ServiceChannelAddonRow], serviceID: Int) -> [BrowseRowDef] {
        var used: Set<String> = []
        let stable = base.map { fallback -> BrowseRowDef in
            for type in [MediaType.movie, .tv] {
                for sort in ServiceRowSort.allCases {
                    guard fallback.id == DiscoveryCatalog.serviceRowID(serviceID: serviceID,
                                                                        mediaType: type, sort: sort),
                          let answer = addons.first(where: {
                              $0.type == type && !used.contains($0.row.id)
                                  && sort.supersedes(addonRowTitle: $0.sourceTitle)
                          }) else { continue }
                    used.insert(answer.row.id)
                    let pager = ServiceChannelRowPager(addon: answer.row, fallback: fallback.loader)
                    return BrowseRowDef(id: fallback.id, title: fallback.title,
                                        heading: answer.row.heading ?? fallback.heading,
                                        owned: fallback.owned,
                                        loader: { try await pager.load($0) })
                }
            }
            return fallback
        }
        let extras = addons.filter { answer in
            !used.contains(answer.row.id)
                && !ServiceRowSort.allCases.contains(where: {
                    $0.supersedes(addonRowTitle: answer.sourceTitle)
                })
        }.map { answer in
            let pager = ServiceChannelRowPager(addon: answer.row)
            return BrowseRowDef(id: answer.row.id, title: answer.row.title, heading: answer.row.heading,
                                loader: { try await pager.load($0) })
        }
        let headCount = stable.prefix {
            $0.id.hasPrefix("service-\(serviceID)-movie-") || $0.id.hasPrefix("service-\(serviceID)-tv-")
        }.count
        return Array(stable.prefix(headCount)) + extras + stable.dropFirst(headCount)
    }
}

/// One streaming service's catalog — "the HBO Max part of the app" (SVC-1).
///
/// Deliberately shaped like `PersonView`: a pushed route with a brand header over rows of the service's titles.
/// Nothing here knows which service it is — the name, logo and provider id all arrive as data from the region
/// directory, so adding a service requires no code.
///
/// Two sources, each doing what it is better at:
/// - **An installed catalog addon leads**, when one covers this service (matched on its declared provider id,
///   never its display name). Those rows carry real charts and a true "recently added" — TMDB has no added-date
///   at all, and ADDON-01 measured TMDB ranking JustWatch's #6 title at popularity 29.
/// - **TMDB provides the depth below**: `discover` with `with_watch_providers` is the only source that pages
///   the whole catalog and filters it, floored on vote count.
/// With no addon installed the screen is exactly the TMDB rows, so nothing here depends on one.
struct ServiceChannelView: View {
    let route: ServiceRoute

    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.locale) private var locale

    /// Built once per resolved service, never in `body`, so focus-driven renders do not recreate loaders.
    @State private var rows: [BrowseRowDef] = []
    /// The billboard's source — the service's Most Popular TMDB row, held separately from the settled rows.
    @State private var heroRow: BrowseRowDef?
    /// The route `heroRow` was chosen for. The billboard belongs to the service, so a filter change keeps it.
    @State private var heroRoute: ServiceRoute?
    @State private var hasAddonRows = false
    /// All / Movies / Series. Held here, not in the pushed row, so coming back from a title's page keeps it.
    @State private var typeFilter: MediaTypeFilter = .all

    private var activeFilter: MediaTypeFilter {
        service.map { ServiceChannelRowPlan.effectiveFilter(typeFilter, carried: $0.mediaTypes) } ?? .all
    }

    /// The market this channel is for (SVC-2): the country the pick was made in, or the viewer's own region
    /// when the route carries none (a deep link, or a service from home).
    private var country: String {
        route.country ?? UserPreferences.effectiveWatchRegion()?.uppercased() ?? ""
    }

    /// Resolved from the route when pushed from a card; from that country's directory when deep-linked by id.
    /// Looking it up in the CURRENT region's catalog alone would leave a foreign service unresolvable, which
    /// renders as "not available in your region" for a channel the viewer deliberately added.
    private var service: WatchService? {
        route.service
            ?? app.serviceCatalog.catalog(forCountry: country)?.service(id: route.id)
            ?? app.serviceCatalog.catalog.service(id: route.id)
    }

    private var directoryState: ServiceDirectoryLoadState {
        app.serviceCatalog.directoryState(for: country)
    }

    private var directoryPresentation: ServiceChannelDirectoryPresentation {
        .resolve(service: service, state: directoryState)
    }

    var body: some View {
        ScrollView {
            // 0, not 32: the billboard is full-height and its rows overlap it (see below), so a gap here
            // would reintroduce the band between the hero and the first row that the overlap removes.
            VStack(alignment: .leading, spacing: 0) {
                if let service {
                    // The same trailer billboard Home and the Browse tabs open with, over this service's
                    // leading row — so a channel reads like "the Netflix part of the app", not a logo above
                    // a list. Full-bleed (no horizontal padding) and OUTSIDE the LazyVStack below, which
                    // culls a mostly-scrolled-off child and would drop the billboard mid-fade.
                    if let lead = heroRow {
                        // Ranked by atlas as Home and Browse are, over this service's own titles; until it answers,
                        // the slides it picked last time for this channel, else the Most Popular row as before.
                        let ranking = ServicePick(serviceID: service.id, country: country).map { pick in
                            FeaturedRanking(surface: .home, app: app, service: pick)
                        }
                        let ranked = ranking.map { $0.base != nil || $0.hasKept } ?? false
                        // The brand rides ON the billboard rather than above it, so the page opens as this
                        // service instead of a label glued to an unrelated hero. A ZStack, not an overlay on
                        // the hero, keeping the brand and billboard in the same fixed-height layout shell.
                        ZStack(alignment: .topLeading) {
                            FeaturedHero(images: app.images,
                                         load: {
                                             let kept = ranked ? ranking?.kept().items ?? [] : []
                                             return kept.isEmpty ? try await heroItems(lead) : kept
                                         },
                                         surfaceKey: surfaceKey(service), maxItems: 20,
                                         ranking: ranked ? ranking : nil)
                                .equatable()
                                .id(surfaceKey(service))
                            brandLockup(service)
                                .padding(.horizontal, 60)
                                .padding(.top, 24)
                        }
                    } else {
                        brandLockup(service).padding(.horizontal, 60).padding(.top, 40)
                    }
                    VStack(alignment: .leading, spacing: 32) {
                        if directoryState == .failed {
                            Button("Try Again") { retryDirectory() }
                                .accessibilityIdentifier("service_directory_retry")
                        }
                        // Page chrome between the hero and the shelves, not a shelf of its own. Only a service that
                        // carries both types has anything to choose, so the others gain no extra focus stop.
                        if MediaTypeFilter.hasChoices(Array(service.mediaTypes)) {
                            MediaTypeFilterPicker(selection: $typeFilter,
                                                  accessibilityID: "service_type_filter", asTabs: true)
                        }
                        // Lazy so the offscreen self-loading rows don't all fire /discover on push
                        // (same reason BrowseView + HomeView use one).
                        LazyVStack(alignment: .leading, spacing: 32) {
                            ForEach(rows) { def in
                                PosterRow(title: def.title, items: [], images: app.images,
                                          initialLoader: def.loader, primaryGenre: def.primaryGenre)
                            }
                        }
                    }
                    // Ride up over the hero's lower third — the same overlap Home and Browse use.
                    .padding(.top, -300)
                    .padding(.horizontal, 60)
                } else if directoryPresentation == .loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 400)
                        .accessibilityLabel("Loading")
                        .padding(.top, 40)
                } else if directoryPresentation == .failed {
                    ContentUnavailableView {
                        Label("Couldn’t load", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("Check your connection and try loading the service directory again.")
                    } actions: {
                        Button("Try Again") { retryDirectory() }
                    }
                    .frame(minHeight: 400)
                    .padding(.top, 40)
                } else {
                    // Only an authoritative successful directory answer may call the service absent.
                    ContentUnavailableView("Service unavailable",
                                           systemImage: "questionmark.circle",
                                           description: Text("This service isn’t listed in \(country.isEmpty ? "your region" : country)."))
                        .frame(minHeight: 400)
                        .padding(.top, 40)
                }
            }
            // Bottom only — the billboard bleeds to the top screen edge (as on Home); the branches
            // without one carry their own top padding.
            .padding(.bottom, 40)
        }
        .task {
            app.serviceCatalog.load(using: app.discovery)
            app.serviceCatalog.hydrate(app.preferences)
            if country != UserPreferences.effectiveWatchRegion()?.uppercased() {
                app.serviceCatalog.loadCountry(country, using: app.discovery)
            }
        }
        // Keyed on the service so a deep link (which arrives with only an id) builds its rows once the
        // directory resolves, and not again on every render. One task settles both sources before publishing
        // row definitions, so a delayed addon cannot insert or remove sections after they have appeared.
        // A filter change re-runs this, which cancels the load still in flight, so a slow answer for a type the viewer
        // has left cannot land over the one they chose.
        .task(id: ServiceChannelLoadKey(service: service, serviceID: route.id,
                                        country: country, filter: activeFilter)) {
            let routeKey = service.map { ServiceRoute(service: $0, country: country) }
                ?? ServiceRoute(id: route.id, country: country)
            let filter = activeFilter
            let types = service.map { ServiceChannelRowPlan.mediaTypes(carried: $0.mediaTypes, filter: filter) } ?? []
            let base = service.map { rowDefinitions(for: $0, types: types, filter: filter) } ?? []
            rows = []
            if heroRoute != routeKey || heroRow == nil {
                heroRow = base.first
                heroRoute = routeKey
            }
            hasAddonRows = false
            // One billboard surface per service, so only the one being shown stays warm — otherwise every
            // service ever opened would keep its own set of trailer players alive for the session.
            app.releaseFeaturedSurfaces(prefix: "service-", keeping: service.map { surfaceKey($0) } ?? "")
            guard let service,
                  let settled = await ServiceChannelRowPlan.settled(
                      base: base, types: types, serviceID: service.id,
                      addons: { await loadAddonRows(types: $0, filter: filter) })
            else { return }
            hasAddonRows = settled.hasAddonRows
            rows = settled.rows
        }
        .accessibilityIdentifier("service_channel")
    }

    private func retryDirectory() {
        if country == UserPreferences.effectiveWatchRegion()?.uppercased() {
            app.serviceCatalog.load(using: app.discovery)
        } else {
            app.serviceCatalog.loadCountry(country, using: app.discovery)
        }
    }

    /// One billboard surface per service PER COUNTRY — Netflix FI and Netflix US are two pages with two sets
    /// of titles, so sharing a key would leave one showing the other's trailer.
    private func surfaceKey(_ service: WatchService) -> String { "service-\(service.id)-\(country)" }

    /// The channel's identity, top-left over the billboard. Purely decorative — nothing here is focusable,
    /// so the hero's own buttons stay the first focus target and Down still reaches the rows.
    private func brandLockup(_ service: WatchService) -> some View {
        HStack(alignment: .center, spacing: 20) {
            ServiceLogo(service: service, images: app.images, side: 96, cornerRadius: 16,
                        size: .w300, plated: true)
            VStack(alignment: .leading, spacing: 4) {
                Text(service.name).font(.title.bold()).accessibilityAddTraits(.isHeader)
                // Availability data is JustWatch's (via TMDB), and TMDB's terms require the credit on each
                // surface that shows it — not once in About. The addon rows are den-atlas's charts, built from
                // Movie of the Night, so the credit names it too once they arrive.
                JustWatchCredit(font: .caption, withMovieOfTheNight: hasAddonRows)
            }
            Spacer(minLength: 0)
        }
        // The hero scrim is at its lightest along the top edge, so the lockup carries its own legibility —
        // the same shadow the billboard gives its own title block.
        .shadow(color: .black.opacity(0.5), radius: 3, y: 1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(service.name). "
            + AppLocalization.justWatchCredit(withMovieOfTheNight: hasAddonRows, locale: locale) + ".")
    }

    /// The billboard's titles — the service's Most Popular row, fetched through that row's own loader so the
    /// hero can't disagree with the row under it. The addon rows aren't used here: they resolve after this
    /// runs, and the hero caches its set for the life of the screen.
    private func heroItems(_ lead: BrowseRowDef) async throws -> [MediaItem] {
        try await lead.loader(1)
    }

    /// Chart + arrivals rows for this service from any installed addon that declares it. Gated through the
    /// same visibility filter as every other discovery surface, and dropped if a row comes back empty.
    private func loadAddonRows(types: Set<MediaType>, filter: MediaTypeFilter) async -> [ServiceChannelAddonRow] {
        guard let service else {
            DenLog.shared.notice(.services, "service channel: no service resolved yet, skipping addon rows")
            return []
        }
        let provider = AddonCatalogProvider(store: app.addonStore, clients: app.addonClients,
                                            registry: app.addonRegistry, metadataCache: app.titleMetadata)
        // Both types at once — awaiting one then the other doubled the wall clock for no reason. Only the
        // types the service actually carries; a movies-only service otherwise paid a guaranteed-empty fetch.
        // This channel's country, not the viewer's — atlas returns a different catalog per market, and that
        // difference is the entire point of a service added from another country.
        let country = self.country
        async let movies = types.contains(.movie)
            ? provider.rows(forService: service.id, type: .movie, country: country) : []
        async let series = types.contains(.tv)
            ? provider.rows(forService: service.id, type: .tv, country: country) : []
        let movieRows = await movies, seriesRows = await series
        DenLog.shared.debug(.services,
                            "service \(service.id): addon rows movie=\(movieRows.count) series=\(seriesRows.count)")
        // The media type has to be in the title. The addon names a row for a mixed browse tab ("New on
        // Netflix"), so once the service name is stripped the movie row and the series row both read "New" —
        // two identically-titled sections on one screen.
        return present(movieRows, service: service, noun: "Movies", type: .movie, filter: filter)
            + present(seriesRows, service: service, noun: "Series", type: .tv, filter: filter)
    }

    /// Gates a fetched addon row and gives it a title that stands on its own under the service header.
    private func present(_ rows: [AddonCatalogRow], service: WatchService, noun: String,
                         type: MediaType, filter: MediaTypeFilter) -> [ServiceChannelAddonRow] {
        rows.compactMap { row -> ServiceChannelAddonRow? in
            let items = app.discoveryVisible(row.items)
            guard !items.isEmpty else { return nil }
            // "Popular on Netflix" under a Netflix header is redundant — the service is already the title.
            let base = Self.sectionTitle(row.title, service: service.name)
            // An arrivals chart is ordered by when each title lands (`soonestArrivalsFirst`); every other chart
            // keeps atlas's own order, because a popularity chart's order is its meaning.
            let shownTitle = filter == .all ? "\(base) \(noun)" : base
            let shownHeading = row.heading.map { heading -> ShelfHeading in
                guard filter == .all else { return heading }
                var args = heading.args
                args["media_type"] = .string(type.rawValue)
                args["names_media_type"] = .string("true")
                return ShelfHeading(id: heading.id, args: args, fallback: shownTitle)
            }
            let shown = AddonCatalogRow(id: row.id, title: shownTitle, heading: shownHeading,
                                        serviceIDs: row.serviceIDs,
                                        items: items.soonestArrivalsFirst(), loadMore: row.loadMore, order: row.order)
            return ServiceChannelAddonRow(type: type, sourceTitle: row.title, row: shown)
        }
    }

    /// "Popular on Netflix" → "Popular" when the header already says Netflix. Falls back to the addon's own
    /// title whenever the name isn't a suffix, so an addon naming rows differently is left alone.
    static func sectionTitle(_ rowTitle: String, service: String) -> String {
        for joiner in [" on ", " — ", ": "] {
            let suffix = joiner + service
            if rowTitle.hasSuffix(suffix) {
                return String(rowTitle.dropLast(suffix.count))
            }
        }
        return rowTitle
    }

    /// The service's rows. The categories come from `DiscoveryCatalog` and the loaders from
    /// `DiscoveryRowFactory` — the one category→loader mapping every other browse surface uses. An earlier
    /// draft hand-rolled both here, which is exactly the per-screen duplication the factory exists to prevent.
    ///
    /// Built from `types` alone, so a Movies or Series filter never constructs, and so never fetches, the other type.
    private func rowDefinitions(for service: WatchService, types: Set<MediaType>,
                                filter: MediaTypeFilter) -> [BrowseRowDef] {
        let index = app.indexAccess
        // Top genres per type, so this service's catalog opens on the genres you actually watch —
        // the same taste ordering the Movies/Series tabs use for their category tail.
        let records = app.discoveryRecords
        let preferred = Dictionary(uniqueKeysWithValues: types.map { type in
            (type, LibraryInsights.topGenres(records, labels: index.labels, mediaType: type, limit: 3))
        })
        return DiscoveryCatalog.serviceCategories(serviceID: service.id,
                                                  mediaTypes: types,
                                                  currentYear: DiscoveryRowFactory.currentYear,
                                                  preferredGenreIDs: preferred,
                                                  minYear: app.preferences.minReleaseYear,
                                                  country: country,
                                                  providerIDs: service.variantIDs)
            .map { cat in
                let title = ServiceChannelRowPlan.title(cat.title, under: filter)
                var args = cat.heading.args
                if filter != .all { args["names_media_type"] = .string("false") }
                let heading = ShelfHeading(id: cat.heading.id, args: args, fallback: title)
                return BrowseRowDef(id: cat.id, title: title, heading: heading,
                             primaryGenre: DiscoveryRowFactory.primaryGenre(for: cat),
                             loader: DiscoveryRowFactory.loader(for: cat, discovery: app.discovery,
                                                                atlas: index.atlas))
            }
    }
}
