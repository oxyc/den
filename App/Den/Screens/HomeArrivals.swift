import DenKit
import SwiftUI

/// Home's arrivals and Coming Soon over the TV's add-on catalogs. The rules live in DenKit `HomeReleases`, which the
/// phone uses too; this is only where the TV's charts come from and how its cards draw the Coming Soon line.
enum HomeArrivals {
    /// The add-on catalogs covering one service, through the TV's catalog provider.
    @MainActor
    static func charts(app: AppModel) -> HomeReleases.ServiceCharts {
        let store = app.addonStore, clients = app.addonClients, registry = app.addonRegistry
        let metadata = app.titleMetadata
        return { serviceID, type, country in
            let provider = AddonCatalogProvider(store: store, clients: clients, registry: registry,
                                                metadataCache: metadata)
            return await provider.rows(forService: serviceID, type: type, country: country)
                .map { HomeReleases.ServiceChart(id: $0.id, items: $0.items) }
        }
    }

    /// Coming Soon names the day and service on each card; every other row keeps its year line.
    static func caption(for row: MediaRow,
                        services: [MediaIdentifier: [String]]) -> ((MediaItem) -> PosterCaption?)? {
        guard row.id == HomeReleases.comingSoonRowID else { return nil }
        return { item in
            HomeReleases.comingCaption(item, services: services[item.identifier] ?? [])
                .map { PosterCaption(text: $0.text, spoken: $0.spoken) }
        }
    }
}

extension MediaRow: HomeReleaseRow {
    func replacingItems(_ items: [MediaItem]) -> MediaRow {
        MediaRow(id: id, heading: heading, items: items, owned: owned)
    }

    static func release(id: String, heading: ShelfHeading, items: [MediaItem]) -> MediaRow {
        MediaRow(id: id, heading: heading, items: items)
    }
}

extension HomeModel {
    /// Home's model over the app's live sources. The service-scoped ones read the picks when they run, not
    /// when the model is built, because the service directory resolves after first paint.
    static func live(app: AppModel) -> HomeModel {
        let picks = { app.serviceCatalog.myServices(app.preferences) }
        let charts = { HomeArrivals.charts(app: app) }
        return HomeModel(discovery: app.discovery, preferences: app.preferences,
                         library: app.library, reco: app.reco, episodeProgress: app.episodeProgress,
                         projection: app.watchedProjection, index: { app.indexAccess }, personalizationRecords: { app.discoveryRecords },
                         servicedProviderIDs: { picks().providerIDs },
                         serviceReleases: { await HomeReleases.load(services: picks(), charts: charts()) },
                         serviceArrivals: { await HomeReleases.arrivals(services: picks(), charts: charts()) },
                         serviceComing: { await HomeReleases.comingSoon(services: picks(), charts: charts()) },
                         savedHome: app.activeProfile.savedHome,
                         kidsAtlas: app.activeProfile.mode == .kid ? { await app.settledAtlas() } : nil)
    }
}
