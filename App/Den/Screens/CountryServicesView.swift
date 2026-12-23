import DenKit
import SwiftUI

/// One country's streaming services, tick the ones you want shelves for (SVC-2).
///
/// Ordered by *that country's* prominence rather than the global one — TMDB ships a per-country
/// `display_priorities` map on the same response, so Viaplay leads in Sweden and Hulu leads in the US
/// instead of both sinking below the worldwide giants.
struct CountryServicesView: View {
    let route: ServiceCountryRoute

    @Environment(AppModel.self) private var app
    @Environment(\.locale) private var locale

    private var catalog: ServiceCatalog? { app.serviceCatalog.catalog(forCountry: route.code) }
    private var state: ServiceDirectoryLoadState { app.serviceCatalog.directoryState(for: route.code) }
    private var isLoading: Bool { state == .loading || state == .refreshing }
    private var failed: Bool { state == .failed }

    private var selectedNames: [String] {
        (catalog?.services ?? [])
            .filter { service in app.preferences.myServicePicks.contains {
                $0.country == route.code && service.matches($0.serviceID) } }
            .map(\.name)
    }

    var body: some View {
        SettingsScreen(route.name, scrollsHeader: true) {
            Form {
                Section {
                    let services = catalog?.services ?? []
                    if services.isEmpty {
                        // Keep ≥1 focusable element so Menu pops to the parent, never the tab bar.
                        SelectRow(isLoading ? "Loading services…"
                                  : failed ? "Couldn’t load services — Try Again"
                                  : "No services listed for \(route.name)", isSelected: false) {
                            if failed { app.serviceCatalog.loadCountry(route.code, using: app.discovery) }
                        }
                            .disabled(!failed)
                            .accessibilityIdentifier("country_services_empty")
                    } else {
                        if isLoading || failed {
                            SelectRow(isLoading ? "Refreshing services…"
                                      : "Couldn’t refresh all services — Try Again", isSelected: false) {
                                if failed { app.serviceCatalog.loadCountry(route.code, using: app.discovery) }
                            }
                                .disabled(!failed)
                                .accessibilityIdentifier("country_services_retry")
                        }
                        ForEach(services) { service in
                            SelectRow(rowTitle(service),
                                      isSelected: pick(service).map(app.preferences.isMyService) ?? false) {
                                if let pick = pick(service) { app.preferences.toggleService(pick) }
                            }
                            .accessibilityIdentifier("country_service_pick_\(service.id)")
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsScrollingHeader(route.name,
                            description: "The streaming services \(route.name) has, most prominent first. "
                            + "Anything you tick gets its own shelf on Home, filled with that country's catalogue.")
                        SelectionSummaryHeader(names: selectedNames, noun: "services", emptyText: "None selected")
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        // Said on the screen where the pick is actually made, so the consequence lands before
                        // the viewer wonders why a title says it isn't available.
                        Text("Shelves come from \(route.name)’s catalogue, but the “where to watch” badges on "
                             + "individual titles still follow your own region.")
                        // TMDB's terms require the JustWatch credit on each surface showing availability.
                        Text(verbatim: AppLocalization.justWatchCredit(locale: locale) + ".")
                    }
                }
            }
        }
        .task { app.serviceCatalog.loadCountry(route.code, using: app.discovery) }
        .accessibilityIdentifier("country_services_screen")
    }

    private func pick(_ service: WatchService) -> ServicePick? {
        ServicePick(serviceID: service.id, country: route.code)
    }

    /// Flags a service that carries only one media type, so picking it doesn't read as broken when the other
    /// shelf is missing on its channel screen.
    private func rowTitle(_ service: WatchService) -> String {
        if service.mediaTypes == [.movie] { return "\(service.name) (movies only)" }
        if service.mediaTypes == [.tv] { return "\(service.name) (series only)" }
        return service.name
    }
}
