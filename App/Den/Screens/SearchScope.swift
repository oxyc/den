import DenKit

enum SearchScope: String, CaseIterable, Identifiable {
    case all, movies, series
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "All"
        case .movies: return "Movies"
        case .series: return "Series"
        }
    }
    var mediaType: MediaType? {
        switch self {
        case .all: return nil
        case .movies: return .movie
        case .series: return .tv
        }
    }
}
