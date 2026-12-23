import DenKit
import Foundation

/// Home's curated spine — the four rows above the endless DT-K tail, plus the paged trending source they
/// share. Split from the main file (which is search + detail + the addon seams) so the shelf composition,
/// which is a product decision people revisit, sits on its own.
extension TMDBDiscovery {
    func trending(_ mediaType: MediaType, _ window: TMDBClient.TrendingWindow,
                  page: Int) async throws -> Page<MediaItem> {
        try await client.trending(mediaType, window, page: page)
    }

    func homeRows() async throws -> [MediaRow] {
        try await homeRows(providerIDs: [])
    }

    /// Home's spine, with **New Releases** scoped to the household's services when it has any.
    ///
    /// Only that row. "Upcoming" stays global on purpose, because TMDB cannot answer it per service at all:
    /// provider data (JustWatch's) describes what is streamable NOW, so "on this service" and "not released yet"
    /// is very nearly an empty intersection. Measured against the live API rather than assumed — Netflix US with
    /// a release window starting tomorrow returns **0** results, with or without the `flatrate` term, while the
    /// same provider filter with no date window returns 4,695 and the same future window with no provider filter
    /// returns 3,690. So a service-scoped Upcoming row would be a permanently empty shelf. The service-aware
    /// "what is coming" has a real source instead — den-atlas's `-coming` charts, which carry an arrival date
    /// TMDB does not have.
    func homeRows(providerIDs: [Int]) async throws -> [MediaRow] {
        try await HomeDiscoveryCatalog(client: client, providerIDs: providerIDs).shelves().map {
            MediaRow(id: $0.id, heading: $0.heading, items: $0.items)
        }
    }
}
