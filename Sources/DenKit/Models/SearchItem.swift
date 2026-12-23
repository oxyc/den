import Foundation

/// One row in a multi-search result list — a title or a person, order preserved
/// (a person result opens their filmography).
public enum SearchItem: Identifiable, Hashable, Sendable {
    case media(MediaItem)
    case person(Person)

    public var id: String {
        switch self {
        case .media(let m): return "\(m.mediaType.rawValue)-\(m.tmdbID.rawValue)"
        case .person(let p): return "person-\(p.id.rawValue)"
        }
    }
}
