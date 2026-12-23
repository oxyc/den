import Foundation

/// A Home row the release rules rebuild: an id, its titles, and a copy of it holding other titles. Each app's own
/// row type conforms, so the rules below are written once.
public protocol HomeReleaseRow {
    var id: String { get }
    var items: [MediaItem] { get }
    /// This row with `items` in place of its titles, keeping everything else it carries.
    func replacingItems(_ items: [MediaItem]) -> Self
    /// A plain discovery row.
    static func release(id: String, heading: ShelfHeading, items: [MediaItem]) -> Self
}

extension DiscoveryShelf: HomeReleaseRow {
    public func replacingItems(_ items: [MediaItem]) -> DiscoveryShelf {
        DiscoveryShelf(id: id, heading: heading, items: items, versionNotes: versionNotes)
    }

    public static func release(id: String, heading: ShelfHeading, items: [MediaItem]) -> DiscoveryShelf {
        DiscoveryShelf(id: id, heading: heading, items: items)
    }
}

/// What has just landed on the household's streaming services, and how that folds into Home's "New Releases";
/// and what is about to, which is Home's "Coming Soon". The TV and the phone both build these rows here.
public enum HomeReleases {
    public static let newReleasesRowID = "new-releases"
    public static let comingSoonRowID = "coming-soon"

    /// One add-on catalog an installed add-on serves for a service: its row id (ending in the catalog id) and titles.
    public struct ServiceChart: Sendable {
        public let id: String
        public let items: [MediaItem]

        public init(id: String, items: [MediaItem]) {
            self.id = id
            self.items = items
        }
    }

    /// The add-on catalogs covering one service for one media type, asked in `country`.
    public typealias ServiceCharts = @Sendable (_ serviceID: Int, _ type: MediaType, _ country: String) async
        -> [ServiceChart]

    /// Both arrivals (`-new`) and Coming Soon (`-coming`) fetched from each picked service in a single concurrent pass.
    public struct Releases: Sendable {
        public let arrivals: [MediaItem]
        public let comingSoon: [PooledTitle]

        public init(arrivals: [MediaItem], comingSoon: [PooledTitle]) {
            self.arrivals = arrivals
            self.comingSoon = comingSoon
        }
    }

    /// Fetch every picked service's charts once concurrently and split them into arrivals (`-new`) and
    /// Coming Soon (`-coming`) in deterministic service order.
    public static func load(services: [ServiceDirectory.Resolved],
                            charts: @escaping ServiceCharts) async -> Releases {
        let fetched = await fetchAll(services: services, charts: charts)
        let newCharts = fetched.flatMap { entry in
            entry.rows.filter { $0.id.hasSuffix("-new") }.map {
                PooledChart(service: entry.serviceName, items: $0.items)
            }
        }
        let comingCharts = fetched.flatMap { entry in
            entry.rows.filter { $0.id.hasSuffix("-coming") }.map {
                PooledChart(service: entry.serviceName, items: $0.items)
            }
        }
        return Releases(
            arrivals: MediaItem.pooledTitles(charts: newCharts).map(\.item),
            comingSoon: MediaItem.pooledTitles(charts: comingCharts)
        )
    }

    /// Atlas's arrivals charts for every picked service, pooled into one list.
    ///
    /// One chart per pick per media type, asked in the country that pick was made in — atlas serves a genuinely
    /// different catalogue per market, which is the whole reason the same service can be picked twice.
    ///
    /// Only the `-new` charts; `-coming` feeds `comingSoon`. `-leaving` is deliberately never consumed: expiry
    /// warnings were judged worthless for these screens.
    ///
    /// A chart that fails contributes nothing rather than failing the row, so a service with no chart simply takes
    /// no turn in the pool, and a household whose add-ons cover none of its services gets the release list alone.
    public static func arrivals(services: [ServiceDirectory.Resolved],
                                charts: @escaping ServiceCharts) async -> [MediaItem] {
        MediaItem.pooledTitles(charts: await pooled(services: services, suffix: "-new", charts: charts)).map(\.item)
    }

    /// What is about to land on the household's services: atlas's `-coming` charts for every pick, pooled, each
    /// title naming the services it is coming to.
    ///
    /// Atlas alone answers this. TMDB's release dates say when a title comes out, not when it reaches a service,
    /// so there is no TMDB fallback: no picks, no add-on covering them, or atlas unreachable is an empty pool, and
    /// the row is not shown.
    public static func comingSoon(services: [ServiceDirectory.Resolved],
                                  charts: @escaping ServiceCharts) async -> [PooledTitle] {
        MediaItem.pooledTitles(charts: await pooled(services: services, suffix: "-coming", charts: charts))
    }

    private struct FetchedServiceCharts: Sendable {
        let index: Int
        let serviceName: String
        let rows: [ServiceChart]
    }

    private struct ChartRequest: Sendable {
        let index: Int
        let serviceID: Int
        let serviceName: String
        let type: MediaType
        let country: String
    }

    private static func fetchAll(services: [ServiceDirectory.Resolved],
                                 charts: @escaping ServiceCharts) async -> [FetchedServiceCharts] {
        var requests: [ChartRequest] = []
        for resolved in services {
            for type in [MediaType.movie, .tv] where resolved.service.carries(type) {
                requests.append(ChartRequest(
                    index: requests.count, serviceID: resolved.service.id,
                    serviceName: resolved.service.name, type: type, country: resolved.country
                ))
            }
        }
        guard !requests.isEmpty else { return [] }
        return await withTaskGroup(of: FetchedServiceCharts.self, returning: [FetchedServiceCharts].self) { group in
            for request in requests {
                group.addTask {
                    let rows = await charts(request.serviceID, request.type, request.country)
                    return FetchedServiceCharts(index: request.index, serviceName: request.serviceName, rows: rows)
                }
            }
            var collected: [FetchedServiceCharts] = []
            collected.reserveCapacity(requests.count)
            for await result in group {
                collected.append(result)
            }
            return collected.sorted { $0.index < $1.index }
        }
    }

    private static func pooled(services: [ServiceDirectory.Resolved], suffix: String,
                               charts: @escaping ServiceCharts) async -> [PooledChart] {
        let fetched = await fetchAll(services: services, charts: charts)
        return fetched.flatMap { entry in
            entry.rows.filter { $0.id.hasSuffix(suffix) }.map {
                PooledChart(service: entry.serviceName, items: $0.items)
            }
        }
    }

    /// Fold the arrivals into "New Releases", leaving every other row exactly as it was. Nothing to fold in leaves
    /// the row untouched: no picks, no add-on covering them, or atlas unreachable all keep the release list.
    public static func merged<Row: HomeReleaseRow>(into rows: [Row], arrivals: [MediaItem]) -> [Row] {
        guard !arrivals.isEmpty else { return rows }
        return rows.map { row in
            guard row.id == newReleasesRowID else { return row }
            return row.replacingItems(MediaItem.newReleases(arrivals: arrivals, releases: row.items))
        }
    }

    /// The rows with the Coming Soon row set to `titles`: straight after New Releases (else before Upcoming, else
    /// last), and absent when there is nothing coming, so an empty pool never leaves a header or skeleton.
    public static func placingComingSoon<Row: HomeReleaseRow>(_ titles: [MediaItem], in rows: [Row]) -> [Row] {
        var out = rows.filter { $0.id != comingSoonRowID }
        guard !titles.isEmpty else { return out }
        let index = out.firstIndex { $0.id == newReleasesRowID }.map { $0 + 1 }
            ?? out.firstIndex { $0.id == "upcoming" } ?? out.endIndex
        out.insert(.release(id: comingSoonRowID, heading: .fixed("shelf.coming_soon", "Coming Soon"),
                            items: titles), at: index)
        return out
    }

    /// A Coming Soon card's line and what VoiceOver says for it.
    public struct Caption: Equatable, Sendable {
        public let text: String
        public let spoken: String
    }

    /// A Coming Soon card's line: the day it lands (with the year when that isn't this one) and the service it is
    /// coming to — "Mar 3 · Netflix", or "Mar 3 · Netflix +1" when it is coming to more than one, so a title on
    /// four services cannot take over the line. VoiceOver hears the full date and every service.
    public static func comingCaption(_ item: MediaItem, services: [String], now: Date = Date(),
                                     calendar: Calendar = .current, locale: Locale = .current) -> Caption? {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let date = item.arrivesAt.map { day in
            (short: calendar.isDate(day, equalTo: now, toGranularity: .year)
                ? day.formatted(style.month(.abbreviated).day())
                : day.formatted(style.month(.abbreviated).day().year()),
             long: day.formatted(style.month(.wide).day().year()))
        }
        let names = services.map(compactServiceName)
        let service = names.first.map { names.count > 1 ? "\($0) +\(names.count - 1)" : $0 }
        let text = [date?.short, service].compactMap { $0 }.joined(separator: " · ")
        guard !text.isEmpty else { return nil }
        let list = ListFormatter()
        list.locale = locale
        let spokenServices = services.isEmpty ? nil : list.string(from: services)
        let spoken = switch (date?.long, spokenServices) {
        case let (day?, on?): "arrives \(day) on \(on)"
        case let (day?, nil): "arrives \(day)"
        case let (nil, on?): "coming to \(on)"
        case (nil, nil): ""
        }
        return Caption(text: text, spoken: spoken)
    }

    /// A service name short enough to sit beside a date on a poster: a marketplace channel ("Max Amazon
    /// Channel") is named by its channel, and anything still longer than 15 characters is cut with an ellipsis.
    public static func compactServiceName(_ name: String) -> String {
        var channel = name
        if let range = channel.range(of: " Amazon Channel", options: [.caseInsensitive, .anchored, .backwards]) {
            channel.removeSubrange(range)
        }
        channel = channel.trimmingCharacters(in: .whitespaces)
        guard channel.count > 15 else { return channel }
        return channel.prefix(14).trimmingCharacters(in: .whitespaces) + "…"
    }
}
