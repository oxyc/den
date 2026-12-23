import Foundation

/// A person (actor / director / creator) — the filmography page subject.
public struct Person: Identifiable, Hashable, Sendable {
    public let id: TMDBID
    public let name: String
    public let biography: String
    public let profilePath: String?
    public let knownForDepartment: String?
    public let birthday: Date?
    public let placeOfBirth: String?

    public init(id: TMDBID, name: String, biography: String, profilePath: String?,
                knownForDepartment: String?, birthday: Date?, placeOfBirth: String?) {
        self.id = id
        self.name = name
        self.biography = biography
        self.profilePath = profilePath
        self.knownForDepartment = knownForDepartment
        self.birthday = birthday
        self.placeOfBirth = placeOfBirth
    }
}

/// One entry in a person's filmography: the work + their role in it.
public struct FilmographyEntry: Identifiable, Hashable, Sendable {
    public let item: MediaItem
    public let role: String            // character (cast) or job (crew)
    public let department: String      // "Acting", "Directing", "Production", … (for tabs)

    public var id: MediaIdentifier { item.identifier }

    public init(item: MediaItem, role: String, department: String = "Acting") {
        self.item = item
        self.role = role
        self.department = department
    }
}
