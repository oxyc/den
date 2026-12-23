import DenKit
import Foundation

/// Home's rows seeded by the household's own library: picks, "Because you watched/added" and a person's
/// filmography. The picks and seed rows are DenKit `HomePersonalRows`, which the phone builds too.
extension HomeModel {
    /// Atlas pools the title-page fan picks; only an absent/unreachable atlas falls back to RecoPipeline.
    func makeYouMightAlsoLike(recent: [LibraryRecord]? = nil) async -> [MediaItem]? {
        let records = if let recent { recent } else { await byRecency() }
        let seeds = records.map(\.id)
        guard !seeds.isEmpty else { return nil }
        let discovery = self.discovery
        return await HomePersonalRows.youMightAlsoLike(
            library: seeds, atlas: index().atlas,
            hydrate: { await discovery.items(for: $0, limit: $0.count) }, fallback: reco)
    }

    /// "Because you watched" and "Because you added … to your Watchlist" rows for the two most recent of each,
    /// from atlas (TMDB recommendations only when atlas is unreachable), deduped against the library and each other.
    func makeSeedRows(recent: [LibraryRecord]? = nil) async -> (watched: [MediaRow], watchlisted: [MediaRow]) {
        let records = if let recent { recent } else { await byRecency() }
        let seeds = HomePersonalRows.seeds(records)
        guard !seeds.isEmpty else { return ([], []) }
        let rows = await HomePersonalRows.seedRows(seeds, library: Set(personalizationRecords().map(\.id)),
                                                   atlas: index().atlas, fallback: reco)
            .map { MediaRow(id: $0.id, heading: $0.heading, items: $0.items) }
        return (rows.filter { $0.id.hasPrefix("byw-") }, rows.filter { $0.id.hasPrefix("wl-") })
    }

    /// A recent title's director/lead filmography, less owned titles; best-effort and empty on a miss.
    func makePeopleRows(recent: [LibraryRecord]? = nil) async -> [MediaRow] {
        let records = if let recent { recent } else { await byRecency() }
        guard let seed = HomePersonalRows.seeds(records, perReason: 1).first(where: { $0.reason == .watched }),
              let bundle = try? await discovery.detail(seed.id) else { return [] }
        struct RowPerson { let id: TMDBID; let name: String; let relation: String }
        let person: RowPerson?
        if let director = bundle.credits.director {
            person = RowPerson(id: director.id, name: director.name, relation: "more_from")
        } else if let lead = bundle.credits.topCast().first {
            person = RowPerson(id: lead.id, name: lead.name, relation: "starring")
        } else {
            person = nil
        }
        guard let person, let filmography = try? await discovery.person(person.id).filmography else { return [] }
        let exclude = Set(personalizationRecords().map(\.id))
        let items = filmography.map(\.item).filter { $0.identifier != seed.id && !exclude.contains($0.identifier) }
        guard !items.isEmpty else { return [] }
        // Name the seed so the row explains where this personalized person came from.
        return [MediaRow(id: "person-\(person.id.rawValue)",
                         heading: .person(person.relation, name: person.name, watchedTitle: seed.title),
                         items: items)]
    }

    /// The library's titles, most recent first. Sorted off the main actor: four rows each sorted the whole library
    /// there as Home's second wave began, right after the first frame of a launch.
    func byRecency() async -> [LibraryRecord] {
        let records = personalizationRecords()
        return await Task.detached(priority: .userInitiated) { HomePersonalRows.byRecency(records) }.value
    }
}
