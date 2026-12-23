import DenKit

extension AppModel {
    /// What decides which service directories Home needs: the watch region and the countries of the picks.
    /// A change to either — including picks that arrive from another device through the settings log — means
    /// `refreshServiceCatalog` has something new to load.
    var serviceCatalogKey: [String] {
        [preferences.watchRegion ?? ""] + Set(preferences.myServicePicks.map(\.country)).sorted()
    }

    /// Load the current region's directory and those of every other country a pick was made in, so Home's
    /// "Your services" shelf shows all of the viewer's picks rather than only the ones nothing else had loaded.
    func refreshServiceCatalog() {
        serviceCatalog.load(using: discovery)
        serviceCatalog.loadPickedCountries(preferences, using: discovery)
    }
}
