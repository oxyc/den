import DenKit
import SwiftUI

/// A horizontal shelf of streaming-service tiles that push into each service's catalog (SVC-1).
///
/// The service analogue of `PosterRow`: same header idiom, same `FocusMemoryRow` bridge (so it gets focus
/// memory + prefetch for free), hosting `ServiceCard` instead of `PosterCard`. Navigation only — it carries no
/// titles, so it needs none of `PosterRow`'s paging or visibility gating.
struct ServiceRow: View {
    var title = "Your services"
    /// Resolved picks, not bare services: the same provider can appear twice for two countries (SVC-2).
    let services: [ServiceDirectory.Resolved]
    /// Countries whose tiles need a suffix — only those where the SAME provider is picked more than once.
    /// A single-country pick stays plain "Netflix"; adding "· FI" to every tile would be noise.
    private var ambiguous: Set<Int> {
        var seen: Set<Int> = [], twice: Set<Int> = []
        for r in services where !seen.insert(r.service.id).inserted { twice.insert(r.service.id) }
        return twice
    }
    let images: TMDBImage

    @Environment(Router.self) private var router

    /// "Netflix" normally; "Netflix · US" only when the same provider is picked in several countries.
    private func label(_ r: ServiceDirectory.Resolved) -> String {
        ambiguous.contains(r.service.id) ? "\(r.service.name) · \(r.country)" : r.service.name
    }

    var body: some View {
        if services.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.title3.bold())
                    .padding(.leading, 8)
                    .accessibilityAddTraits(.isHeader)
                FocusMemoryRow(items: services, itemWidth: 203, itemHeight: 226,
                               prefetchURL: { images.logo($0.service.logoPath, .w154) },
                               accessibilityID: { "service_\($0.service.id)_\($0.country)" },
                               accessibilityLabel: { label($0) },
                               onSelect: { router.push(ServiceRoute($0)) },
                               content: { resolved, focused in
                    ServiceCard(service: resolved.service, images: images, width: 150, focused: focused,
                                caption: ambiguous.contains(resolved.service.id) ? resolved.country : nil)
                })
                // Availability is JustWatch data via TMDB, and TMDB's terms require the credit on each surface
                // that shows it. One line under the shelf covers the whole row.
                JustWatchCredit()
                    .padding(.leading, 8)
            }
            .accessibilityIdentifier("row_\(title)")
        }
    }
}
