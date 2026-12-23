import Foundation

/// Working top-level destinations in the native mobile client.
///
/// Keep this list honest: discovery and profile switching belong here only after their shared
/// presenters exist. A visible destination must always lead to a useful screen.
enum MobileSection: String, Hashable, Identifiable {
    case home
    case search
    case movies
    case series
    case library
    case watchlist
    case watched
    case downloads
    case devices
    case settings

    var id: String { rawValue }

    func title(locale: Locale) -> String {
        MobileLocalization.string(titleKey, locale: locale)
    }

    private var titleKey: String {
        switch self {
        case .home: "Home"
        case .search: "Search"
        case .movies: "Movies"
        case .series: "Series"
        case .library: "Library"
        case .watchlist: "Watchlist"
        case .watched: "Watched"
        case .downloads: "Downloads"
        case .devices: "Linked Devices"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "house"
        case .search: "magnifyingglass"
        case .movies: "film"
        case .series: "tv"
        case .library: "rectangle.stack"
        case .watchlist: "bookmark"
        case .watched: "checkmark.circle"
        case .downloads: "arrow.down.circle"
        case .devices: "rectangle.connected.to.line.below"
        case .settings: "gearshape"
        }
    }
}
