import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

struct MobileHomeServicesFailure: View {
    let failedCountries: [String]
    let retainsServices: Bool
    let isRetrying: Bool
    let retry: () -> Void
    @Environment(\.locale) private var locale

    private var countryNames: String {
        let names = failedCountries.map { locale.localizedString(forRegionCode: $0) ?? $0 }
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                MobileLocalization.string(
                    retainsServices ? "Some services couldn’t refresh" : "Couldn’t load your services",
                    locale: locale
                ),
                systemImage: "wifi.exclamationmark"
            )
            .font(.headline)
            Text(MobileLocalization.format("Services for %@ couldn’t be refreshed.", locale: locale, countryNames))
                .font(.subheadline)
                .foregroundStyle(MobileTheme.muted)
            Button(MobileLocalization.string(isRetrying ? "Trying again…" : "Retry", locale: locale), action: retry)
                .buttonStyle(.bordered)
                .disabled(isRetrying)
                .accessibilityIdentifier("mobile_home_services_retry")
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
        .accessibilityIdentifier("mobile_home_services_failure")
    }
}

@MainActor
@Observable
final class MobileHomeServicesModel {
    typealias CountryLoader = @Sendable (String) async throws -> MobileHomeServiceCountryFetch

    private(set) var picked: [ServiceDirectory.Resolved] = []
    private(set) var failedCountries: [String] = []
    private(set) var isLoading = false
    private var generation: UInt64 = 0
    private var authority: String?
    private var catalogs: [String: ServiceCatalog] = [:]

    func load(client: TMDBClient, preferences: PairedPlaybackPreferences?, authority requestedAuthority: String,
              retryFailuresOnly: Bool = false, fetch: CountryLoader? = nil) async {
        let home = (preferences?.watchRegion ?? Locale.current.region?.identifier ?? "US").uppercased()
        let picks = preferences?.servicePicks ?? []
        let countries = MobileHomeServicePresentation.countries(for: picks)
        let replacesAuthority = authority != requestedAuthority
        let requestedCountries = begin(
            authority: requestedAuthority, countries: countries, retryFailuresOnly: retryFailuresOnly
        )
        guard !requestedCountries.isEmpty else {
            if replacesAuthority { generation &+= 1 }
            return
        }
        generation &+= 1
        let expected = generation
        let operation: CountryLoader = fetch ?? { country in
            try await Self.loadCountry(country, client: client)
        }

        let results = await Self.fetch(requestedCountries, using: operation)
        guard expected == generation, authority == requestedAuthority, !Task.isCancelled else { return }
        publish(results, countries: countries, picks: picks, home: home)
    }

    func invalidate() {
        generation &+= 1
        isLoading = false
    }

    func isCurrent(authority requestedAuthority: String) -> Bool {
        authority == requestedAuthority
    }

    private func begin(authority requestedAuthority: String, countries: [String],
                       retryFailuresOnly: Bool) -> [String] {
        let replacesAuthority = authority != requestedAuthority
        guard replacesAuthority || !isLoading else { return [] }
        if replacesAuthority {
            authority = requestedAuthority
            catalogs = [:]
            picked = []
            failedCountries = []
        }
        guard !countries.isEmpty else {
            catalogs = [:]
            picked = []
            failedCountries = []
            isLoading = false
            return []
        }
        let requested = retryFailuresOnly && !replacesAuthority
            ? failedCountries.filter(countries.contains)
            : countries
        isLoading = !requested.isEmpty
        return requested
    }

    private static func fetch(_ countries: [String], using operation: @escaping CountryLoader) async
        -> [MobileHomeServiceCountryResult] {
        await withTaskGroup(
            of: MobileHomeServiceCountryResult.self, returning: [MobileHomeServiceCountryResult].self
        ) { group in
            for country in countries {
                group.addTask {
                    do {
                        return .loaded(country, try await operation(country))
                    } catch {
                        return .failed(country)
                    }
                }
            }
            var results: [MobileHomeServiceCountryResult] = []
            for await result in group { results.append(result) }
            return results
        }
    }

    /// Matches `TMDBDiscovery.watchServicesResult`: either media-type half is usable, while an incomplete
    /// answer remains failed so Retry asks for both halves again and can replace it with an authoritative result.
    private static func loadCountry(_ country: String, client: TMDBClient) async throws
        -> MobileHomeServiceCountryFetch {
        async let movies = try? await client.watchProviders(mediaType: .movie, region: country)
        async let series = try? await client.watchProviders(mediaType: .tv, region: country)
        let (movieServices, seriesServices) = await (movies, series)
        guard movieServices != nil || seriesServices != nil else { throw URLError(.cannotLoadFromNetwork) }
        let movie = ServiceCatalog(region: country, services: movieServices ?? [])
        let show = ServiceCatalog(region: country, services: seriesServices ?? [])
        return MobileHomeServiceCountryFetch(
            catalog: movie.merging(show) ?? movie,
            complete: movieServices != nil && seriesServices != nil
        )
    }

    private func publish(_ results: [MobileHomeServiceCountryResult], countries: [String],
                         picks: [ServicePick], home: String) {
        var failed = Set(failedCountries).intersection(countries)
        for result in results {
            switch result {
            case .loaded(let country, let fetch):
                self.catalogs[country] = fetch.complete
                    ? fetch.catalog
                    : (self.catalogs[country]?.merging(fetch.catalog) ?? fetch.catalog)
                if fetch.complete { failed.remove(country) } else { failed.insert(country) }
            case .failed(let country):
                failed.insert(country)
            }
        }
        failedCountries = failed.sorted()
        isLoading = false
        let resolved = MobileHomeServicePresentation.resolve(picks: picks, catalogs: self.catalogs, home: home)
        if MobileHomeServicePresentation.requiresPublication(current: picked, fresh: resolved) {
            picked = resolved
        }
    }
}

struct MobileHomeServiceCountryFetch: Sendable {
    let catalog: ServiceCatalog
    let complete: Bool

    init(catalog: ServiceCatalog, complete: Bool = true) {
        self.catalog = catalog
        self.complete = complete
    }
}

private enum MobileHomeServiceCountryResult: Sendable {
    case loaded(String, MobileHomeServiceCountryFetch)
    case failed(String)
}

enum MobileHomeServicePresentation {
    static func authority(viewer: String, libraryIdentity: ObjectIdentifier,
                          region: String, picks: [ServicePick]) -> String {
        let selected = picks.map { "\($0.country):\($0.serviceID)" }.sorted().joined(separator: ",")
        return "\(viewer):\(libraryIdentity):\(region.uppercased()):\(selected)"
    }

    static func requiresPublication(current: [ServiceDirectory.Resolved],
                                    fresh: [ServiceDirectory.Resolved]) -> Bool {
        current != fresh
    }

    static func countries(for picks: some Collection<ServicePick>) -> [String] {
        Set(picks.map(\.country)).sorted()
    }

    static func resolve(picks: some Collection<ServicePick>, catalogs: [String: ServiceCatalog],
                        home: String) -> [ServiceDirectory.Resolved] {
        ServiceDirectory(catalogs: catalogs).resolve(picks, home: home)
    }

    static func ambiguousServiceIDs(_ services: [ServiceDirectory.Resolved]) -> Set<Int> {
        var seen: Set<Int> = []
        var repeated: Set<Int> = []
        for resolved in services where !seen.insert(resolved.service.id).inserted {
            repeated.insert(resolved.service.id)
        }
        return repeated
    }
}

struct MobileServiceHomeRail: View {
    let services: [ServiceDirectory.Resolved]
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let cardWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    private let images = TMDBImage()
    private var ambiguous: Set<Int> { MobileHomeServicePresentation.ambiguousServiceIDs(services) }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Services").font(.title3.bold()).padding(.horizontal, inset)
            ScrollView(.horizontal) {
                MobileWindowedLazyHStack(services, id: { $0.id }, spacing: 14) { resolved in
                        NavigationLink {
                            MobileServiceChannelView(
                                service: resolved.service, country: resolved.country,
                                state: state, library: library,
                                context: context, cardWidth: cardWidth
                            )
                            .mobilePresentationRoute()
                        } label: {
                            VStack(spacing: 9) {
                                MobileArtwork(
                                    url: images.logo(resolved.service.logoPath, .w185),
                                    title: resolved.service.name
                                )
                                    .frame(width: tile, height: tile)
                                    .padding(12)
                                    .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: 24))
                                Text(resolved.service.name).font(.caption.weight(.semibold)).lineLimit(1)
                                    .frame(width: tile + 24)
                                if ambiguous.contains(resolved.service.id) {
                                    Text(resolved.country)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(MobileTheme.muted)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            ambiguous.contains(resolved.service.id)
                                ? "\(resolved.service.name), \(resolved.country)" : resolved.service.name
                        )
                        .accessibilityIdentifier(
                            "mobile_service_\(resolved.service.id)_\(resolved.country)"
                        )
                } placeholder: { resolved in
                    VStack(spacing: 9) {
                        Color.clear.frame(width: tile + 24, height: tile + 24)
                        Text(resolved.service.name).font(.caption.weight(.semibold)).lineLimit(1)
                            .frame(width: tile + 24)
                        if ambiguous.contains(resolved.service.id) {
                            Text(resolved.country).font(.caption2.weight(.semibold))
                        }
                    }
                    .hidden()
                }
                .padding(.horizontal, inset)
            }
            .mobileScrollRestoration("rail:services", initialEdge: .leading)
            .scrollIndicators(.hidden)
            // The services are JustWatch's directory; TMDB's terms require the credit on each surface showing it.
            Text(verbatim: AppLocalization.justWatchCredit(locale: locale))
                .font(.caption2)
                .foregroundStyle(MobileTheme.muted)
                .padding(.horizontal, inset)
        }
    }

    private var inset: CGFloat { horizontalSizeClass == .regular ? 28 : 16 }
    private var tile: CGFloat { horizontalSizeClass == .regular ? 104 : 82 }
}
