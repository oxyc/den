import Foundation

/// The five top-level destinations + a Settings gear.
/// Order = tab-bar order: Search (icon, far left) · Home · Movies · Series · Watchlist.
enum AppTab: String, CaseIterable, Identifiable, Hashable {
    case search, home, movies, series, watchlist

    /// Search + Settings render icon-only (de-emphasized chrome); the rest are labelled.
    var isIconOnly: Bool { self == .search }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .movies: return "Movies"
        case .series: return "Series"
        case .search: return "Search"
        case .watchlist: return "Watchlist"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house"
        case .movies: return "film"
        // "tv".fill (auto-applied on selection) renders a white screen unlike the other
        // icons; "rectangle.stack" fills uniformly, so the selected state matches.
        case .series: return "rectangle.stack"
        case .search: return "magnifyingglass"
        case .watchlist: return "bookmark"
        }
    }

    /// Accessibility id for the tab's content root (UI tests assert focus here).
    var accessibilityID: String { "tab_\(rawValue)" }
}
