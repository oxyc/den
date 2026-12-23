import Foundation

/// Service directories for MORE THAN ONE country (SVC-2).
///
/// `ServiceCatalog` is deliberately single-country and its `merging` refuses a cross-region merge — "there is
/// no correct merge of two different countries' catalogs", because an id's presence is exactly the
/// region-specific fact being modelled. That refusal is right, so this does not fight it: it keeps each
/// country's catalog separate and resolves ACROSS them, which also preserves the one thing a merge would
/// destroy — which country a service was picked from, so the picker can say so.
///
/// Why this exists: the picker only ever offered the current region's directory, so a viewer in Uruguay could
/// not add Yle Areena and a viewer in Finland could not add Hulu or Paramount+ (TMDB lists neither for FI).
/// Worse, `resolve` drops ids the current region cannot account for — so a cross-country pick was stored in
/// preferences and then silently vanished on the next launch.
public struct ServiceDirectory: Sendable, Equatable, Codable {
    /// Catalogs by ISO-3166 country code. The viewer's own region is just one entry among them.
    public private(set) var catalogs: [String: ServiceCatalog]

    public static let empty = ServiceDirectory(catalogs: [:])

    public init(catalogs: [String: ServiceCatalog] = [:]) {
        self.catalogs = catalogs
    }

    public var isEmpty: Bool { catalogs.values.allSatisfy(\.isEmpty) }

    /// Countries with a directory loaded, in code order (stable for display and for tests).
    public var countries: [String] { catalogs.keys.sorted() }

    /// Add or replace one country's directory. Keyed on the catalog's OWN region rather than a separately
    /// passed code, so an entry can't be filed under a country it doesn't describe.
    public mutating func store(_ catalog: ServiceCatalog) {
        guard !catalog.region.isEmpty else { return }
        catalogs[catalog.region] = catalog
    }

    public mutating func remove(country: String) {
        catalogs.removeValue(forKey: country)
    }

    public func catalog(for country: String) -> ServiceCatalog? { catalogs[country] }

    /// One resolved pick: the service, and the country it was picked IN.
    ///
    /// Deliberately one entry PER PICK rather than per service. An earlier version deduped to a single
    /// entry listing every country carrying the service, which cannot express the thing this feature
    /// exists for — wanting Netflix Finland AND Netflix US as two shelves, because atlas serves genuinely
    /// different catalogs for them.
    public struct Resolved: Sendable, Hashable, Identifiable {
        public let pick: ServicePick
        /// As that country's directory describes it — name, logo and prominence are per-market.
        public let service: WatchService

        public var id: String { pick.storageValue }
        public var country: String { pick.country }

        public init(pick: ServicePick, service: WatchService) {
            self.pick = pick
            self.service = service
        }
    }

    /// Picks resolved against the country each was made in.
    ///
    /// `home` leads and keeps its own catalog's display order, because the viewer's own region is the one
    /// they think in; other countries follow alphabetically, each in its own order. A pick whose country
    /// has no loaded directory is skipped here and reported by `unresolved`.
    public func resolve(_ picks: some Collection<ServicePick>, home: String) -> [Resolved] {
        let byCountry = Dictionary(grouping: picks, by: \.country)
        let order = [home] + countries.filter { $0 != home }
        var out: [Resolved] = []
        for country in order {
            guard let catalog = catalogs[country], let wanted = byCountry[country] else { continue }
            let ids = Set(wanted.map(\.serviceID))
            // Walk the CATALOG, not the picks, so rows come out in that market's display order.
            for service in catalog.resolve(ids) {
                guard let pick = wanted.first(where: { service.matches($0.serviceID) }) else { continue }
                out.append(Resolved(pick: pick, service: service))
            }
        }
        return out
    }

    /// Picks no loaded directory can account for — either the country was never loaded, or that country
    /// does not carry the service. Reported rather than dropped, so a pick never vanishes without trace.
    public func unresolved(_ picks: some Collection<ServicePick>) -> Set<ServicePick> {
        var out: Set<ServicePick> = []
        for pick in picks {
            guard let catalog = catalogs[pick.country],
                  catalog.unresolved([pick.serviceID]).isEmpty
            else { out.insert(pick); continue }
        }
        return out
    }

    /// Countries carrying `serviceID`, from the directories currently loaded. Used to suggest where an
    /// unresolvable pick might live.
    public func countriesCarrying(_ serviceID: Int) -> [String] {
        countries.filter { catalogs[$0]?.services.contains { $0.matches(serviceID) } == true }
    }
}
