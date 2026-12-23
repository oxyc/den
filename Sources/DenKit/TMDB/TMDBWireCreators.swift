import Foundation

extension TMDBWire.TVDetail {
    /// A TV `created_by` entry. Every field is optional so one malformed creator costs that creator, not the
    /// whole detail page.
    struct CreatorDTO: Decodable { let id: TMDBID?; let name: String?; let profilePath: String? }

    /// Named creators, one per person, as crew credited with the job "Creator".
    var creators: [CrewMember] {
        (createdBy ?? []).compactMap { creator -> CrewMember? in
            guard let id = creator.id, let name = creator.name, !name.isEmpty else { return nil }
            return CrewMember(id: id, name: name, job: "Creator", department: "Writing",
                              profilePath: creator.profilePath)
        }
        .uniqued(by: \.id)
    }
}
