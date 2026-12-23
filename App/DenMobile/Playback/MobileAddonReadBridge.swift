import DenKit
import DenLibraryClient
import Foundation
import Observation

struct MobileAddonCatalogRoute: Hashable {
    let baseURL: URL
    let addon: HearthReadAddon
    let catalog: HearthReadCatalog
    var initialArguments: [String: HearthReadArgumentValue] = [:]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.baseURL == rhs.baseURL && lhs.addon.authority == rhs.addon.authority
            && lhs.catalog == rhs.catalog && lhs.initialArguments == rhs.initialArguments
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(baseURL)
        hasher.combine(addon.authority)
        hasher.combine(catalog)
        hasher.combine(initialArguments)
    }
}

struct MobileAddonItemRoute: Hashable {
    let baseURL: URL
    let identity: AddonContentIdentity
    var requestedVideoID: String?
}

/// Discovers configured Hearth read-resources catalogs and owns profile-scoped `addon-state-v1` on iOS.
@MainActor
@Observable
final class MobileAddonReadBridge {
    struct Shelf: Identifiable, Equatable {
        let id: String
        let baseURL: URL
        let addon: HearthReadAddon
        let catalog: HearthReadCatalog
        var arguments: [String: HearthReadArgumentValue]
        var items: [HearthReadCatalogItem]
    }

    private(set) var addons: [(baseURL: URL, addon: HearthReadAddon)] = []
    private(set) var shelves: [Shelf] = []
    private(set) var updateRequired = false
    private(set) var isLoading = false

    @ObservationIgnored private var stores: [String: AddonContentStateStore] = [:]
    @ObservationIgnored private var visitorScopeID: ObjectIdentifier?
    @ObservationIgnored private var visitorStore = AddonContentStateStore(defaults: nil)

    func stateStore(for state: MobileAppState, library: LibraryModel) -> AddonContentStateStore {
        if let session = state.pairedLibrarySession, session.library === library {
            if session.activeProfile?.role == .visitor {
                let libraryID = ObjectIdentifier(library)
                if visitorScopeID != libraryID {
                    visitorScopeID = libraryID
                    visitorStore = AddonContentStateStore(defaults: nil)
                }
                return visitorStore
            }
            let profileID = session.activeProfile?.id.rawValue ?? "owner"
            let cacheKey = "paired:\(ObjectIdentifier(session)):\(ObjectIdentifier(library)):\(profileID)"
            if let existing = stores[cacheKey] { return existing }
            let suite = UserDefaults(suiteName: "den.mobile.addon-state.paired:\(profileID)")
            let store = AddonContentStateStore(defaults: suite) { [weak session, weak library] key, value in
                guard let session, let library else { return }
                Task { _ = await session.recordAddonStateEntry(key: key, value: value, from: library) }
            }
            stores[cacheKey] = store
            return store
        }
        let cacheKey = "local:\(ObjectIdentifier(library))"
        if let existing = stores[cacheKey] { return existing }
        let suite = UserDefaults(suiteName: "den.mobile.addon-state.local")
        let store = AddonContentStateStore(defaults: suite)
        stores[cacheKey] = store
        return store
    }

    func projectionContext(
        for state: MobileAppState, library: LibraryModel, locale: String = Locale.current.identifier
    ) -> HearthReadProjectionContext {
        if let session = state.pairedLibrarySession, session.library === library {
            return session.addonProjectionContext(interfaceLocale: locale)
        }
        return HearthReadProjectionContext(
            interfaceLocale: locale,
            profileID: "owner",
            contentPolicy: .init(maximumAge: nil, unknownRatings: .allow, revision: "local"),
            kidApprovals: []
        )
    }

    func readBases(for state: MobileAppState, library: LibraryModel) async -> [URL] {
        if let session = state.pairedLibrarySession, session.library === library, session.status == .ready {
            return await session.addonReadBases()
        }
        return await state.localAddonReadBases()
    }

    func refresh(
        state: MobileAppState,
        library: LibraryModel,
        http: any HTTPClient,
        basesOverride: [URL]? = nil,
        locale: String = Locale.current.identifier
    ) async {
        if let session = state.pairedLibrarySession, session.library === library,
           session.status == .ready, session.activeProfile?.role != .visitor {
            let synced = await session.syncedAddonState()
            let pending = stateStore(for: state, library: library).merge(synced)
            for (key, value) in pending {
                _ = await session.recordAddonStateEntry(key: key, value: value, from: library)
            }
        }
        let bases: [URL]
        if let basesOverride {
            bases = basesOverride
        } else {
            bases = await readBases(for: state, library: library)
        }
        guard !bases.isEmpty else {
            addons = []
            shelves = []
            updateRequired = false
            isLoading = false
            return
        }
        let context = projectionContext(for: state, library: library, locale: locale)
        isLoading = true
        updateRequired = false
        let found = await HearthReadBrowser(product: .appleMobile, http: http, context: context)
            .discover(bases: bases)
        addons = found.addons
        shelves = found.shelves.map {
            Shelf(id: $0.id, baseURL: $0.baseURL, addon: $0.addon, catalog: $0.catalog,
                  arguments: $0.arguments, items: $0.items)
        }
        updateRequired = found.updateRequired
        isLoading = false
        state.noteAddonActivityBaseURL(bases.first)
        if let profileID = state.activeActivityProfileID() {
            _ = await state.addonActivity.refreshSettings(profileID: profileID, baseURL: bases.first)
        }
    }

    func fetchCatalog(
        route: MobileAddonCatalogRoute,
        arguments: [String: HearthReadArgumentValue],
        context: HearthReadProjectionContext,
        http: any HTTPClient
    ) async throws -> [HearthReadCatalogItem] {
        try await HearthReadBrowser(product: .appleMobile, http: http, context: context)
            .catalog(baseURL: route.baseURL, addon: route.addon, catalog: route.catalog, arguments: arguments)
    }

    func fetchMetadata(
        baseURL: URL, identity: AddonContentIdentity,
        context: HearthReadProjectionContext, http: any HTTPClient
    ) async throws -> HearthReadMetadata {
        try await HearthReadBrowser(product: .appleMobile, http: http, context: context)
            .metadata(baseURL: baseURL, identity: identity)
    }

    func fetchPlayback(
        baseURL: URL, video: HearthReadVideo,
        context: HearthReadProjectionContext, http: any HTTPClient
    ) async -> (answer: HearthReadSourceAnswer?, subtitles: [HearthReadSubtitleTrack]) {
        await HearthReadBrowser(product: .appleMobile, http: http, context: context)
            .playback(baseURL: baseURL, video: video)
    }
}
