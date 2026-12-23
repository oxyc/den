import Foundation

/// A streaming service that exists in a region — "Netflix", "HBO Max", "Viaplay" — as published by TMDB's
/// `/watch/providers/{movie|tv}` directory (JustWatch-sourced).
///
/// Distinct from `MediaDetail.WatchProvider`, which is *one title's* availability. This is the **directory**:
/// what services a region has at all, which is what a service picker and the service rows are built from.
/// Ids are JustWatch's; an id means the same service everywhere, but WHICH services a region lists varies, so
/// the directory is always fetched per region, never hardcoded.
public struct WatchService: Identifiable, Hashable, Sendable, Codable {
    public let id: Int
    public let name: String
    public let logoPath: String?
    /// TMDB's own ordering hint for the region (lower = more prominent). Drives default picker order so the
    /// app doesn't invent a ranking of services.
    public let displayPriority: Int
    /// Which media types the service carries here. A few services are movies-only or series-only, and a
    /// picker that offers a service with nothing behind it for the current tab reads as broken.
    public let mediaTypes: Set<MediaType>
    /// Tier/channel variants folded into this entry ("Netflix Standard with Ads" → Netflix). A saved pick is
    /// just an id, and which variant wins the fold depends on TMDB's `display_priority` — which can change. So
    /// a pick made last week can stop matching `id` and silently disappear. Matching these too makes the pick
    /// survive that.
    public let variantIDs: Set<Int>

    public init(id: Int, name: String, logoPath: String?, displayPriority: Int,
                mediaTypes: Set<MediaType>, variantIDs: Set<Int> = []) {
        self.id = id
        self.name = name
        self.logoPath = logoPath
        self.displayPriority = displayPriority
        self.mediaTypes = mediaTypes
        self.variantIDs = variantIDs
    }

    /// Whether a saved pick refers to this service — its primary id, or any variant folded into it.
    public func matches(_ pickedID: Int) -> Bool { id == pickedID || variantIDs.contains(pickedID) }

    public func carries(_ mediaType: MediaType) -> Bool { mediaTypes.contains(mediaType) }
}

/// The region's service directory, merged across movie + series.
///
/// Deliberately **not** shaped like `GenreCatalog` (a bundled compile-time table): the service list is
/// per-region and changes as licensing does, so it is fetched at runtime and cached. Callers must therefore
/// handle "not loaded yet" — `ServiceCatalog.empty` is a valid state, and a UI built on it must hide rather
/// than show a broken shelf.
public struct ServiceCatalog: Sendable, Equatable, Codable {
    /// ISO-3166 region these services were resolved for. A catalog is only valid for its own region.
    public let region: String
    public let services: [WatchService]

    public static let empty = ServiceCatalog(region: "", services: [])

    public init(region: String, services: [WatchService]) {
        self.region = region
        self.services = services.sorted {
            ($0.displayPriority, $0.name) < ($1.displayPriority, $1.name)
        }
    }

    public var isEmpty: Bool { services.isEmpty }

    public func service(id: Int) -> WatchService? { services.first { $0.id == id } }

    /// Services carrying `mediaType`, in display order.
    public func services(for mediaType: MediaType) -> [WatchService] {
        services.filter { $0.carries(mediaType) }
    }

    /// The user's picked ids resolved to services, in the catalog's display order (not the order picked) so
    /// rows stay stable as the selection changes. Ids absent from this region are dropped — a service picked
    /// in another region must not produce an empty row here.
    public func resolve(_ ids: some Collection<Int>) -> [WatchService] {
        let wanted = Set(ids)
        return services.filter { service in wanted.contains { service.matches($0) } }
    }

    /// Picked ids this region's directory can't account for at all — not as a primary id, nor as a folded
    /// variant. These have no shelf here; the caller decides how to say so.
    public func unresolved(_ ids: some Collection<Int>) -> Set<Int> {
        Set(ids).filter { picked in !services.contains { $0.matches(picked) } }
    }

    /// Merges another media type's directory in, unioning `mediaTypes` for services present in both.
    /// Returns `nil` on a region mismatch rather than silently returning half the answer — the caller decides
    /// (there is no correct merge of two different countries' catalogs).
    public func merging(_ other: ServiceCatalog) -> ServiceCatalog? {
        guard region.isEmpty || other.region.isEmpty || region == other.region else { return nil }
        var byID: [Int: WatchService] = [:]
        for service in services + other.services {
            if let existing = byID[service.id] {
                byID[service.id] = WatchService(
                    id: existing.id,
                    name: existing.name,
                    logoPath: existing.logoPath ?? service.logoPath,
                    displayPriority: min(existing.displayPriority, service.displayPriority),
                    mediaTypes: existing.mediaTypes.union(service.mediaTypes),
                    variantIDs: existing.variantIDs.union(service.variantIDs))
            } else {
                byID[service.id] = service
            }
        }
        return ServiceCatalog(region: region.isEmpty ? other.region : region, services: Array(byID.values))
    }
}
