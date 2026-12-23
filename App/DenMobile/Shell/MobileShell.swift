import DenKit
import DenLibraryClient
import SwiftUI

/// Den's own bottom navigation around the shared library client. The same destinations and chrome are used on
/// iPhone and iPad: size class changes content density, never the information architecture.
struct MobileShell: View {
    let state: MobileAppState
    let library: LibraryModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @State private var router = MobileRouter()

    init(state: MobileAppState, library: LibraryModel, router: MobileRouter = MobileRouter()) {
        self.state = state
        self.library = library
        _router = State(initialValue: router)
    }

    var body: some View {
        ZStack {
            compactShell
                .allowsHitTesting(state.nativePlayback.player == nil)
                .accessibilityHidden(state.nativePlayback.player != nil)
            if let session = state.nativePlayback.player {
                MobileNativePlayerView(
                    session: session,
                    releaseSources: state.nativePlayback.choices,
                    isChoosingRelease: state.nativePlayback.isReleasePickerPresented,
                    isLoadingReleases: state.nativePlayback.phase == .resolving,
                    releaseWait: state.nativePlayback.sourceWait,
                    sourceNotice: state.nativePlayback.sourceNotice,
                    handoffFailure: state.nativePlayback.handoffFailure,
                    onClose: { state.nativePlayback.dismissPlayer() },
                    onChangeSource: { Task { await state.nativePlayback.changeSource() } },
                    onRetrySource: { Task { await state.nativePlayback.retryActiveSourceRefresh() } },
                    onSelectRelease: { source in
                        Task { await state.nativePlayback.choose(source) }
                    },
                    onCancelRelease: { state.nativePlayback.cancelChoosing() },
                    ownsSession: { state.nativePlayback.player?.id == session.id }
                )
                .id(session.id)
                .performanceRoute(.player, covering: true)
                .zIndex(100)
            }
        }
        .tint(MobileTheme.accent)
        .preferredColorScheme(.dark)
        .background(MobileTheme.background.ignoresSafeArea())
        .environment(\.mobileRouter, router)
        .focusedSceneValue(\.mobileRouter, router)
        .onReceive(NotificationCenter.default.publisher(for: .denOpenRemote)) { _ in
            router.showHome()
        }
        .onReceive(NotificationCenter.default.publisher(for: .denOpenURL)) { note in
            guard let url = note.object as? URL else { return }
            route(url)
            _ = MobileAppRuntime.shared.consumePendingURL()
        }
        .onAppear {
            router.activateContentContext(contentContext)
            state.activateSourceCacheWarmScope(sourceCapabilityAuthority)
            if let url = MobileAppRuntime.shared.consumePendingURL() { route(url) }
        }
        .onChange(of: contentContext) { _, context in
            state.activateSourceCacheWarmScope(state.playbackSourceAuthority(for: context))
            router.activateContentContext(context)
        }
        .onChange(of: sourceCapabilityAuthority) { _, authority in
            state.activateSourceCacheWarmScope(authority)
        }
        .onDisappear { state.cancelSourceCacheWarm() }
        .alert(
            MobileLocalization.string("Progress not saved", locale: locale),
            isPresented: dismissedFinalReceiptPresented
        ) {
            Button(MobileLocalization.string("Try Again", locale: locale)) {
                state.nativePlayback.retryDismissedFinalReceipt()
            }
            .disabled(!state.nativePlayback.dismissedFinalReceiptRetryAvailable)
            .accessibilityIdentifier("mobile_dismissed_progress_retry")
            Button(MobileLocalization.string("Leave Unsaved", locale: locale), role: .destructive) {
                state.nativePlayback.abandonDismissedFinalReceipt()
            }
            .accessibilityIdentifier("mobile_dismissed_progress_abandon")
        } message: {
            Text(verbatim: MobileLocalization.string(
                state.nativePlayback.dismissedFinalReceiptFailure ?? "", locale: locale
            ))
        }
        .task(id: "\(library.contentRevision):\(interfaceLanguage.rawValue):\(scenePhase):\(state.externalContentRevision)") {
            guard scenePhase != .background else { return }
            // Foreground re-entry is a retry boundary for a previous Core Spotlight failure even when the library
            // itself did not change. Widget persistence is owned independently inside the publication owner.
            await state.publishExternalContent(library: library, language: interfaceLanguage)
        }
    }

    private var interfaceLanguage: InterfaceLanguage {
        state.pairedLibrarySession?.presentationInterfaceLanguage ?? .english
    }

    private var dismissedFinalReceiptPresented: Binding<Bool> {
        Binding(
            get: { state.nativePlayback.dismissedFinalReceiptFailure != nil },
            // The system sets this false after either alert action. Only the explicit Leave Unsaved action abandons
            // the receipt; Try Again keeps it until durable acceptance or another visible rejection.
            set: { _ in }
        )
    }

    /// Add-on/policy changes retire source work without replacing retained navigation for the same viewer.
    private var sourceCapabilityAuthority: MobilePlaybackSourceAuthority {
        state.playbackSourceAuthority(for: contentContext)
    }

    private var compactShell: some View {
        // UIKit inserts a private "More" navigation controller as soon as a TabView has six children. Den has
        // six visible destinations (and several retained secondary ones), so tagging every section directly made
        // Settings a push inside that invisible controller and produced two back buttons. Keep exactly five
        // system hosts and retain Den's independent NavigationStacks inside their related host instead.
        TabView(selection: hostSelection) {
            tab(.home, rootRequest: router.homeRootRequest) {
                MobileHomeView(state: state, library: library)
                    .performanceRoute(.home)
            }
            .tag(MobileTabHost.home)
            if router.retains(.search) {
                tab(.search, rootRequest: router.searchRootRequest) {
                    MobileSearchView(
                        state: state, library: library, focusRequest: router.searchFocusRequest,
                        route: router.searchRoute
                    )
                    .performanceRoute(.search)
                }
                .tag(MobileTabHost.search)
            }
            ZStack {
                if router.retains(.movies) {
                    tab(.movies) {
                        MobileBrowseView(kind: .movies, state: state, library: library)
                            .performanceRoute(.movies)
                    }
                }
                if router.retains(.series) {
                    tab(.series) {
                        MobileBrowseView(kind: .series, state: state, library: library)
                            .performanceRoute(.series)
                    }
                }
            }
            .tag(MobileTabHost.browse)
            ZStack {
                if router.retains(.watchlist) {
                    tab(.watchlist) {
                        MobileWatchlistView(state: state, library: library)
                            .performanceRoute(.watchlist)
                    }
                }
                if router.retains(.library) {
                    tab(.library) {
                        MobileLibraryView(state: state, library: library)
                            .performanceRoute(.watchlist)
                    }
                }
                if router.retains(.watched) {
                    tab(.watched) {
                        MobileLibraryView(state: state, library: library)
                            .performanceRoute(.watchlist)
                    }
                }
                if router.retains(.downloads) {
                    tab(.downloads) {
                        MobileLibraryView(state: state, library: library)
                            .performanceRoute(.watchlist)
                    }
                }
            }
            .tag(MobileTabHost.library)
            ZStack {
                if router.retains(.settings) {
                    tab(.settings) {
                        MobileFoundationStatusView(state: state)
                            .performanceRoute(.settings)
                            .settingsSignposts(state: state)
                    }
                }
                if router.retains(.devices) {
                    tab(.devices) {
                        MobileFoundationStatusView(state: state)
                            .performanceRoute(.settings)
                            .settingsSignposts(state: state)
                    }
                }
            }
            .tag(MobileTabHost.settings)
        }
        // TabView keeps each visited NavigationStack and its lazy scroll state alive instead of rebuilding the
        // complete route tree on every bottom-bar selection. Den still owns the visible glass navigation.
        .toolbar(.hidden, for: .tabBar)
        // Keep the final row/control clear of the floating glass navigation on every destination. The inset
        // reserves the navigation itself; spacing is the breathing room between scroll content and its glass.
        .safeAreaInset(edge: .bottom, spacing: 16) {
            MobileBottomNavigation(
                selection: $router.compactSelection,
                onSelect: { section in
                    if section == .home {
                        router.showHome()
                    } else if section == .search {
                        router.showSearch()
                    } else {
                        router.compactSelection = section
                    }
                }
            )
        }
    }

    private var hostSelection: Binding<MobileTabHost> {
        Binding(
            get: { MobileTabHost(section: router.compactSelection) },
            set: { host in
                guard MobileTabHost(section: router.compactSelection) != host else { return }
                router.compactSelection = host.defaultSection
            }
        )
    }

    private func tab<Content: View>(
        _ section: MobileSection,
        rootRequest: Int = 0,
        @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationStack {
            content()
                .background(MobileInteractivePop())
                .navigationDestination(item: deepLinkedItem(for: section)) { item in
                    MobileDetailView(
                        state: state, library: library, item: item,
                        allowsDiscovery: true, context: contentContext
                    )
                    .mobilePresentationRoute()
                    .performanceRoute(.title)
                }
                .navigationDestination(item: deepLinkedPerson(for: section)) { id in
                    MobilePersonView(personID: id, state: state, library: library, context: contentContext)
                        .mobilePresentationRoute()
                }
                .navigationDestination(for: MobileAddonCatalogRoute.self) { route in
                    MobileAddonCatalogView(route: route, state: state, library: library, context: contentContext)
                        .mobilePresentationRoute()
                }
                .navigationDestination(for: MobileAddonItemRoute.self) { route in
                    MobileAddonDetailView(route: route, state: state, library: library, context: contentContext)
                        .mobilePresentationRoute()
                }
                .mobilePresentationRoute()
        }
            .mobilePresentationNavigation()
            .environment(\.mobilePresentationContext, presentationContext(for: section))
            .id(MobileStackIdentity(context: contentContext, rootRequest: rootRequest))
            .toolbar(.hidden, for: .navigationBar)
            .opacity(router.compactSelection == section ? 1 : 0)
            .allowsHitTesting(router.compactSelection == section)
            .accessibilityHidden(router.compactSelection != section)
            .zIndex(router.compactSelection == section ? 1 : 0)
    }

    /// Changing profile authority replaces every retained navigation stack, so a pushed destination cannot bridge
    /// two profiles. Detail views also enforce this context independently as defense in depth.
    private var contentContext: MobileContentContext {
        MobileContentContext(state: state, library: library)
    }

    private func deepLinkedItem(for section: MobileSection) -> Binding<MediaItem?> {
        Binding(
            get: { router.detailItem(for: section) },
            set: { router.setDetailItem($0, for: section) }
        )
    }

    private func deepLinkedPerson(for section: MobileSection) -> Binding<TMDBID?> {
        Binding(
            get: { router.detailPerson(for: section) },
            set: { router.setDetailPerson($0, for: section) }
        )
    }

    private func presentationContext(for section: MobileSection) -> MobilePresentationContext {
        MobilePresentationContext(
            destinationSelected: router.compactSelection == section,
            sceneActive: scenePhase == .active,
            playerCovered: state.nativePlayback.player != nil
        )
    }

    private func route(_ url: URL) {
        router.handle(url, in: contentContext)
    }

}

enum MobileTabHost: String, CaseIterable, Hashable {
    case home
    case search
    case browse
    case library
    case settings

    init(section: MobileSection) {
        switch section {
        case .home: self = .home
        case .search: self = .search
        case .movies, .series: self = .browse
        case .library, .watchlist, .watched, .downloads: self = .library
        case .devices, .settings: self = .settings
        }
    }

    var defaultSection: MobileSection {
        switch self {
        case .home: .home
        case .search: .search
        case .browse: .movies
        case .library: .watchlist
        case .settings: .settings
        }
    }
}

private struct MobileStackIdentity: Hashable {
    let context: MobileContentContext
    let rootRequest: Int
}

private struct MobileBottomNavigation: View {
    @Binding var selection: MobileSection
    let onSelect: (MobileSection) -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale

    // The web shell's primary destinations, moved to the bottom for touch. Watchlist is a first-class page on
    // every client; it must not be hidden inside Home or behind an unrelated Library destination.
    private let destinations: [MobileSection] = [.home, .search, .movies, .series, .watchlist, .settings]

    var body: some View {
        HStack(spacing: horizontalSizeClass == .regular ? 12 : 2) {
            ForEach(destinations) { section in
                Button {
                    onSelect(section)
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: selection == section ? selectedSymbol(section) : section.systemImage)
                            .font(.system(size: 17, weight: .semibold))
                        Text(section.title(locale: locale)).font(.caption2.weight(.semibold)).lineLimit(1)
                    }
                    .foregroundStyle(selection == section ? MobileTheme.foreground : MobileTheme.muted)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mobile_tab_\(section.rawValue)")
                .accessibilityAddTraits(selection == section ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            if #available(iOS 26.0, *) {
                Color.clear.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
            } else {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay { RoundedRectangle(cornerRadius: 26).stroke(.white.opacity(0.14), lineWidth: 0.75) }
            }
        }
        .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 10)
        .padding(.bottom, 4)
    }

    private func selectedSymbol(_ section: MobileSection) -> String {
        switch section {
        case .home: "house.fill"
        case .movies: "film.fill"
        case .series: "tv.fill"
        case .watchlist: "bookmark.fill"
        case .library: "rectangle.stack.fill"
        case .settings: "gearshape.fill"
        default: section.systemImage
        }
    }
}
