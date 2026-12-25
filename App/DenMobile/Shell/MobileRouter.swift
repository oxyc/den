import Observation
import DenKit
import SwiftUI

struct MobileSearchRoute: Equatable {
    let query: String
    let scope: TitleSearchScope
    let facetID: String?

    init(query: String, scope: TitleSearchScope, facetID: String? = nil) {
        self.query = query
        self.scope = scope
        self.facetID = facetID
    }
}

/// Scene-local mobile navigation state.
///
/// iPhone and iPad deliberately share one destination model and the same bottom navigation. The shell owns one
/// instance per window; unlike the tvOS router, this is deliberately not global.
@MainActor
@Observable
final class MobileRouter {
    var compactSelection: MobileSection = .home {
        didSet {
            retainedSections.insert(compactSelection)
            if compactSelection != oldValue {
                ScreenMetrics.beginTransition(to: compactSelection.performanceRoute)
            }
        }
    }
    /// Build the six primary tab roots with the shell. `TabView` keeps their NavigationStacks dormant until
    /// selected, but SwiftUI pays the generic/view metadata cost before the first tap instead of inside its
    /// transition. Secondary Library/Watched/Downloads/Devices roots remain demand-retained.
    private(set) var retainedSections: Set<MobileSection> = [
        .home, .search, .movies, .series, .watchlist, .settings,
    ]
    private(set) var searchFocusRequest = 0
    private(set) var searchRoute: MobileSearchRoute?
    private(set) var homeRootRequest = 0
    private(set) var searchRootRequest = 0
    private var detailItems: [MobileSection: MediaItem] = [:]
    private var detailPeople: [MobileSection: TMDBID] = [:]
    private var scrollPositions: [String: ScrollPosition] = [:]
    private var settledScrollOffsets: [String: CGPoint] = [:]
    private var contentContext: MobileContentContext?

    func retains(_ section: MobileSection) -> Bool { retainedSections.contains(section) }

    func showHome() {
        if compactSelection == .home {
            // A second Home tap is an explicit return-to-top action. Discard only Home's vertical position;
            // horizontal rail positions remain useful context when the user scrolls back down. The stack identity
            // change below then mounts Home at its declared top edge instead of immediately restoring the old point.
            resetScrollPositions(namespacePrefix: "home:", component: "vertical")
            homeRootRequest &+= 1
        }
        compactSelection = .home
    }

    func showLibrary() {
        compactSelection = .watchlist
    }

    func showSearch() {
        resetSearchStack()
        searchRoute = nil
        compactSelection = .search
        searchFocusRequest &+= 1
    }

    func showSearch(_ route: MobileSearchRoute) {
        resetSearchStack()
        searchRoute = route
        compactSelection = .search
        searchFocusRequest &+= 1
    }

    func showSettings() {
        compactSelection = .settings
    }

    /// Called by the registered URL entry through MobileShell, and shared by parser/router integration tests.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "den" else { return false }
        let host = url.host?.lowercased()
        guard let link = DenContentLink.parse(url) else {
            // Keep the existing Search recovery, without trusting a title/query from rejected input.
            if host == "media" || host == "search" { showSearch(.init(query: "", scope: .all)) }
            return false
        }
        switch link {
        case .media(let identifier, let title):
            showDetail(MediaItem(
                identifier: identifier, title: title, overview: "", posterPath: nil,
                backdropPath: nil, voteAverage: 0, releaseDate: nil
            ))
        case .search(let query): showSearch(.init(query: query, scope: .all))
        case .person(let id): showPerson(id)
        case .tab(let tab): showTab(tab)
        case .remote: showHome()
        case .settings(nil): showSettings()
        // Settings sub-screens, services, release lists, seasons and the sample clip are Apple TV screens.
        case .settings, .service, .sources, .season, .samplePlayback: return false
        }
        return true
    }

    private func showTab(_ tab: DenContentLink.Tab) {
        switch tab {
        case .home: showHome()
        case .search: showSearch()
        case .movies: compactSelection = .movies
        case .series: compactSelection = .series
        case .watchlist: showLibrary()
        case .settings: showSettings()
        }
    }

    /// Accept an external route under one exact viewer authority. SwiftUI can deliver the matching context-change
    /// callback after the URL notification; activating here first makes that later callback a no-op instead of
    /// erasing the new viewer's route. A real replacement still clears every previous-viewer destination and offset.
    @discardableResult
    func handle(_ url: URL, in context: MobileContentContext) -> Bool {
        activateContentContext(context)
        return handle(url)
    }

    func activateContentContext(_ context: MobileContentContext) {
        guard contentContext != context else { return }
        if contentContext != nil { resetContentNavigation() }
        contentContext = context
    }

    /// A retained tab must not reopen a previous viewer's deep link when its NavigationStack is recreated.
    func resetContentNavigation() {
        detailItems.removeAll()
        detailPeople.removeAll()
        searchRoute = nil
        scrollPositions.removeAll()
        settledScrollOffsets.removeAll()
        homeRootRequest &+= 1
        searchRootRequest &+= 1
    }

    private func resetSearchStack() {
        detailItems[.search] = nil
        detailPeople[.search] = nil
        searchRootRequest &+= 1
    }

    func showDetail(_ item: MediaItem) {
        let section = Self.detailSection(for: compactSelection)
        if section != compactSelection { compactSelection = section }
        ScreenMetrics.beginTransition(to: .title)
        detailPeople[section] = nil
        detailItems[section] = item
    }

    func detailItem(for section: MobileSection) -> MediaItem? { detailItems[section] }

    func setDetailItem(_ item: MediaItem?, for section: MobileSection) {
        detailItems[section] = item
    }

    /// A person's filmography, pushed over the current section like a title.
    func showPerson(_ id: TMDBID) {
        let section = Self.detailSection(for: compactSelection)
        if section != compactSelection { compactSelection = section }
        ScreenMetrics.beginTransition(to: .person)
        detailItems[section] = nil
        detailPeople[section] = id
    }

    func detailPerson(for section: MobileSection) -> TMDBID? { detailPeople[section] }

    func setDetailPerson(_ id: TMDBID?, for section: MobileSection) {
        detailPeople[section] = id
    }

    static func detailSection(for section: MobileSection) -> MobileSection {
        switch section {
        case .settings, .devices: .home
        default: section
        }
    }

    /// Navigation pushes may reconstruct lazy page and rail content. Keeping the point-based position in the
    /// scene router makes a pop restore the exact pixel offset instead of merely the first visible item. A surface
    /// reads it when it appears and saves it when it disappears; it is never bound live (`mobileScrollRestoration`).
    func savedScrollPosition(for key: String) -> ScrollPosition? { scrollPositions[key] }

    /// Writing the value already stored would still notify every observer of the dictionary, so an unchanged one is
    /// not written.
    func saveScrollPosition(_ position: ScrollPosition, for key: String) {
        guard scrollPositions[key] != position else { return }
        scrollPositions[key] = position
    }

    func settledScrollOffset(for key: String) -> CGPoint? { settledScrollOffsets[key] }

    func rememberSettledScrollOffset(_ offset: CGPoint, for key: String) {
        guard settledScrollOffsets[key] != offset else { return }
        settledScrollOffsets[key] = offset
    }

    private func resetScrollPositions(namespacePrefix: String, component: String) {
        let suffix = ":\(component)"
        scrollPositions.keys
            .filter { $0.hasPrefix(namespacePrefix) && $0.hasSuffix(suffix) }
            .forEach { scrollPositions.removeValue(forKey: $0) }
        settledScrollOffsets.keys
            .filter { $0.hasPrefix(namespacePrefix) && $0.hasSuffix(suffix) }
            .forEach { settledScrollOffsets.removeValue(forKey: $0) }
    }

}

private struct MobileRouterEnvironmentKey: EnvironmentKey {
    static let defaultValue: MobileRouter? = nil
}

extension EnvironmentValues {
    var mobileRouter: MobileRouter? {
        get { self[MobileRouterEnvironmentKey.self] }
        set { self[MobileRouterEnvironmentKey.self] = newValue }
    }
}

private struct MobileRouterFocusedValueKey: FocusedValueKey {
    typealias Value = MobileRouter
}

extension FocusedValues {
    var mobileRouter: MobileRouter? {
        get { self[MobileRouterFocusedValueKey.self] }
        set { self[MobileRouterFocusedValueKey.self] = newValue }
    }
}

/// Hardware-keyboard navigation for iPad and iPhone without adding duplicate visible controls.
struct MobileNavigationCommands: Commands {
    @FocusedValue(\.mobileRouter) private var router

    var body: some Commands {
        CommandMenu("Navigate") {
            Button("Home") { router?.showHome() }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(router == nil)
            Button("Library") { router?.showLibrary() }
                .keyboardShortcut("2", modifiers: .command)
                .disabled(router == nil)
            Button("Search") { router?.showSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(router == nil)
            Divider()
            Button("Settings") { router?.showSettings() }
                .keyboardShortcut(",", modifiers: .command)
                .disabled(router == nil)
        }
    }
}
