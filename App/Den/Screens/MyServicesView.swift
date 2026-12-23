import DenKit
import SwiftUI

/// Pick the streaming services to get catalog shelves for — by country (SVC-1 / SVC-2).
///
/// The first screen is the **country list**, not your own region's services, because a service only exists
/// in a market: provider ids are region-scoped, and den-atlas returns genuinely different catalogues per
/// country, so "Netflix Finland" and "Netflix US" are two different shelves. Leading with the country makes
/// that the first thing the picker says, instead of hiding it behind an "add from elsewhere" afterthought.
///
/// Your own region leads, then the countries you already have services in — the rest is an A–Z tail almost
/// nobody scrolls. 139 countries is far too many to search on a remote, so "the ones you actually use first"
/// does the work a search field would.
struct MyServicesView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.locale) private var locale

    private var region: String { UserPreferences.effectiveWatchRegion()?.uppercased() ?? "" }
    private var picks: Set<ServicePick> { app.preferences.myServicePicks }

    /// Your region, then every country you have services in, most services first.
    ///
    /// Synthesised from the device when the fetched list hasn't arrived (or failed), so your own region is
    /// reachable even with no network — otherwise a failed country list would lock you out of the services
    /// you already have.
    private var mine: [WatchRegion] {
        let picked = Set(picks.map(\.country)).subtracting([region]).sorted {
            count($0) == count($1) ? $0 < $1 : count($0) > count($1)
        }
        return ((region.isEmpty ? [] : [region]) + picked).compactMap(named)
    }

    private var rest: [WatchRegion] {
        let shown = Set(mine.map(\.code))
        return app.serviceCatalog.regions.filter { !shown.contains($0.code) }
    }

    private var selectedNames: [String] {
        app.serviceCatalog.myServices(app.preferences).map { resolved in
            resolved.country == region ? resolved.service.name : "\(resolved.service.name) (\(resolved.country))"
        }
    }

    var body: some View {
        SettingsScreen("My Services", scrollsHeader: true) {
            Form {
                Section {
                    if app.serviceCatalog.regionListState == .failed {
                        SelectRow("Try Again", isSelected: false) {
                            app.serviceCatalog.loadRegions(using: app.discovery)
                        }
                        .accessibilityIdentifier("countries_retry")
                    }
                    if mine.isEmpty && rest.isEmpty {
                        // Keep ≥1 focusable element so Menu pops to the parent, never the tab bar.
                        // "Loading" only while a fetch is really running — an empty list that has stopped
                        // loading is a failure, and saying "loading" about it never resolves.
                        SelectRow(app.serviceCatalog.regionListState != .failed
                                  ? "Loading countries…"
                                  : "Couldn’t load the country list. Check your TMDB key in Settings.",
                                  isSelected: false) {}
                            .disabled(true)
                            .accessibilityIdentifier("countries_empty")
                    } else {
                        ForEach(mine) { row($0) }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        SettingsScrollingHeader("My Services",
                            description: "Services are licensed per country, so pick them by country. Open one "
                            + "to choose its services — each becomes a brand tile on Home, filled with that "
                            + "country’s catalogue and ranked to your taste.")
                        // "What's selected" belongs at the top of a select list (CLAUDE.md), as in every other
                        // hide/select screen.
                        SelectionSummaryHeader(names: selectedNames, noun: "services", emptyText: "None selected")
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        // The one thing a service from another country does NOT do, said once rather than left
                        // to read as a bug: shelves come from that country's catalogue, but per-title
                        // "where to watch" is region-scoped by TMDB.
                        Text("Services from another country get their own shelves, but the “where to watch” "
                             + "badges on individual titles still follow your own region.")
                        // TMDB's terms require the JustWatch credit on each surface showing availability.
                        Text(verbatim: AppLocalization.justWatchCredit(locale: locale) + ".")
                    }
                }

                if !rest.isEmpty {
                    Section {
                        ForEach(rest) { row($0) }
                    } header: {
                        Text("All countries").textCase(nil)
                    }
                }
            }
        }
        .task {
            app.serviceCatalog.loadRegions(using: app.discovery)
            app.serviceCatalog.load(using: app.discovery)
            app.serviceCatalog.hydrate(app.preferences)
        }
        .accessibilityIdentifier("my_services_screen")
    }

    /// A country row: its name, and how many of its services you've picked. The pick count is the only
    /// per-country state worth showing — a service count would need that country's directory fetched, which
    /// is 139 requests for a list nobody reads that way.
    private func row(_ country: WatchRegion) -> some View {
        NavigationLink(value: ServiceCountryRoute(country)) {
            HStack {
                Text(country.code == region ? "\(country.name) (your region)" : country.name)
                Spacer()
                CountBadge(count(country.code))
            }
        }
        .accessibilityIdentifier("country_\(country.code)")
    }

    private func count(_ code: String) -> Int { picks.filter { $0.country == code }.count }

    /// A country by code, named from the fetched list when it's loaded and from the device otherwise.
    private func named(_ code: String) -> WatchRegion? {
        app.serviceCatalog.regions.first { $0.code == code }
            ?? WatchRegion(code: code, name: Locale.current.localizedString(forRegionCode: code) ?? code)
    }
}
