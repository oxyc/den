import DenKit
import SwiftUI

/// A push to a person's filmography (distinct from `MediaIdentifier` so the two
/// `navigationDestination(for:)` registrations don't collide).
struct PersonRoute: Hashable {
    let id: TMDBID
}

/// A push to a streaming service's catalog — "the HBO Max part of the app" (SVC-1).
///
/// Carries the resolved `WatchService` when pushed from a card, so the brand header paints on frame 1 without
/// waiting for the per-region directory. A `den://service/<id>` deep link has only the id (the directory may not
/// be loaded yet), so the screen resolves it once the directory arrives.
struct ServiceRoute: Hashable {
    let id: Int
    var service: WatchService?
    /// Which country's shelf this is (SVC-2). The addon catalogs take an explicit country and return
    /// genuinely different titles per market, so Netflix FI and Netflix US are two routes, not one.
    /// nil = the viewer's own region, which is what a deep link without a country means.
    var country: String?

    init(id: Int, country: String? = nil) { self.id = id; self.service = nil; self.country = country }
    init(service: WatchService, country: String? = nil) {
        self.id = service.id
        self.service = service
        self.country = country
    }
    init(_ resolved: ServiceDirectory.Resolved) {
        self.id = resolved.service.id
        self.service = resolved.service
        self.country = resolved.country
    }
}

/// A push to the (secondary) Sources screen for a title.
struct SourcesRoute: Hashable {
    let identifier: MediaIdentifier
    /// For a series, the specific episode whose streams to show (the one Play targets) — a series has no
    /// title-level streams, they're per-episode. nil for a movie.
    var season: Int?
    var episode: Int?
}

/// A queued release's own status page. Selecting a card on Home lands here first so progress and
/// troubleshooting details don't have to compete for space on the shelf; the page offers the title as a
/// deliberate next step instead of silently treating the card as a series/movie link.
struct DownloadRoute: Hashable {
    let id: String
}

/// Deep-linkable Settings sub-screens (`den://settings/<case>`).
enum SettingsRoute: String, Hashable, CaseIterable {
    case subtitles, terms, licences, servers, simkl, tmdbKey, advanced, diagnostics
    case plugins, addonActivity, hiddenGenres, hiddenLanguages, minYear, subtitleLanguages, audioLanguage, interfaceLanguage
    case myServices, watchRegion
    /// A Kid's own age limit, changed from its Owner-PIN-gated Settings.
    case kidPolicy
    case parentalControls, profiles, linkPhone, subtitlesPerLanguage
    case omdbKey, contentWarningsKey, warningsShown, ratingSources
    /// FP-3 — pin a dataset plugin's Ed25519 signing key.
    case datasetTrust
    /// The SIMKL watchlist removals the removals latch holds, listed in full, with Approve.
    case simklHeldRemovals
    /// Settings › Linked devices › Recovery code (den-spec wire/recovery-code.md).
    case recoveryCode
    /// Settings › Linked devices › Assistants: who may change the library, with a revoke each.
    case assistants
    /// Settings › Linked devices › Wake controller: mint the one-time credential for this household's
    /// LAN-local controller. Household management, never a profile preference.
    case wakeController

    /// Routes that edit only the active viewer's presentation/discovery choices. Every other route manages the
    /// household and must remain unreachable from Kid and Visitor, including through a deep link.
    var isPersonal: Bool {
        switch self {
        case .subtitles, .terms, .licences, .hiddenGenres, .hiddenLanguages, .minYear, .subtitleLanguages,
             .audioLanguage, .interfaceLanguage, .subtitlesPerLanguage, .warningsShown, .ratingSources,
             .myServices, .watchRegion, .kidPolicy:
            true
        default:
            false
        }
    }
}

/// The exact profile-session authority used for every Settings route admission. Keeping the runtime id in the
/// decision prevents a Kid -> Owner -> Kid replacement from publishing a route held by the first Kid.
struct SettingsRouteAuthority: Equatable {
    let runtimeAuthorityID: String
    let mode: ProfileMode
    let isPersistentKid: Bool
    let kidSettingsAuthorized: Bool
    /// Legacy Owner owns native tracker transport. A persistent Owner administers its profile-scoped transport on Web.
    var trackerManagementAvailable = true

    func decision(for route: SettingsRoute) -> SettingsRouteDecision {
        switch mode {
        case .owner:
            if !trackerManagementAvailable,
               route == .simkl || route == .simklHeldRemovals {
                return .refuse(.unavailable)
            }
            return route == .kidPolicy ? .refuse(.profileRole) : .allow
        case .visitor:
            return route.isPersonal && route != .kidPolicy ? .allow : .refuse(.profileRole)
        case .kid:
            if route == .addonActivity {
                guard isPersistentKid else { return .refuse(.persistentKidRequired) }
                return kidSettingsAuthorized ? .allow : .holdForKidUnlock
            }
            guard route.isPersonal else { return .refuse(.profileRole) }
            if route == .kidPolicy, !isPersistentKid { return .refuse(.persistentKidRequired) }
            return kidSettingsAuthorized ? .allow : .holdForKidUnlock
        }
    }
}

enum SettingsRouteDecision: Equatable {
    case allow
    case holdForKidUnlock
    case refuse(SettingsRouteRefusal)
}

enum SettingsRouteRefusal: Equatable {
    case profileRole
    case persistentKidRequired
    case unavailable

    var message: LocalizedStringKey {
        switch self {
        case .profileRole: "This setting isn’t available for the current profile."
        case .persistentKidRequired: "Age limit is available only for a persistent Kid profile."
        case .unavailable: "Settings aren’t ready for the current profile."
        }
    }
}

/// The screen each `SettingsRoute` pushes. A view rather than an inline closure so the Settings stack can
/// tag every sub-screen with one `.logScreen` breadcrumb.
struct SettingsDestination: View {
    @Environment(Router.self) private var router
    let route: SettingsRoute

    @ViewBuilder
    var body: some View {
        switch router.settingsDecision(for: route) {
        case .allow:
            destination
        case .holdForKidUnlock:
            KidSettingsGateView()
        case .refuse(let reason):
            SettingsRouteRefusalView(reason: reason)
        }
    }

    @ViewBuilder
    private var destination: some View {
        switch route {
        case .subtitles: SubtitleLanguageView()
        case .terms: TermsView()
        case .licences: LicencesView()
        case .servers: AddServerView()
        case .simkl: SimklConnectView()
        case .simklHeldRemovals: SimklHeldRemovalsView()
        case .tmdbKey: TMDBKeyView()
        case .omdbKey: OMDbKeyView()
        case .contentWarningsKey: ContentWarningsKeyView()
        case .warningsShown: ContentWarningsShownView()
        case .ratingSources: RatingSourcesView()
        case .advanced: AdvancedSettingsView()
        case .diagnostics: DiagnosticsView()
        case .plugins: PluginsView()
        case .addonActivity: AddonActivitySettingsView()
        case .datasetTrust: DatasetTrustView()
        case .linkPhone: LinkPhoneView()
        case .recoveryCode: RecoveryCodeView()
        case .assistants: AssistantsView()
        case .wakeController: WakeControllerEnrollmentView()
        case .hiddenGenres: HiddenGenresView()
        case .hiddenLanguages: HiddenLanguagesView()
        case .minYear: MinReleaseYearView()
        case .myServices: MyServicesView()
        case .watchRegion: WatchRegionView()
        case .kidPolicy: KidPolicyView()
        case .subtitleLanguages: SubtitleLanguagesView()
        case .subtitlesPerLanguage: SubtitlesPerLanguageView()
        case .audioLanguage: AudioLanguageView()
        case .interfaceLanguage: InterfaceLanguageView()
        case .parentalControls: ParentalControlsView()
        case .profiles: ProfilesSetupView()
        }
    }
}

private struct SettingsRouteRefusalView: View {
    let reason: SettingsRouteRefusal

    var body: some View {
        SettingsScreen("Setting unavailable") {
            Form {
                Section {
                    Label(reason.message, systemImage: "lock.fill")
                }
            }
        }
        .accessibilityIdentifier("settings_route_refused")
    }
}

/// One country's service picker (SVC-2). Carries the name so the screen has a title before its directory
/// loads — the country list already knows it, and refetching 139 regions to render a header would be absurd.
struct ServiceCountryRoute: Hashable {
    let code: String
    let name: String

    init(_ region: WatchRegion) {
        self.code = region.code
        self.name = region.name
    }
}

extension View {
    /// Registers Den's shared navigation destinations on a `NavigationStack` root,
    /// so any poster (in any tab) can push detail → person.
    func denDestinations() -> some View {
        self
            .navigationDestination(for: MediaIdentifier.self) { id in
                DetailView(identifier: id).logScreen("detail \(id)").performanceRoute(.title)
            }
            .navigationDestination(for: PersonRoute.self) { route in
                PersonView(personID: route.id).logScreen("person \(route.id)").performanceRoute(.person)
            }
            .navigationDestination(for: ServiceRoute.self) { route in
                ServiceChannelView(route: route).logScreen("service \(route.id) \(route.country ?? "home")")
                    .performanceRoute(.other)
            }
            .navigationDestination(for: SourcesRoute.self) { route in
                SourcesView(identifier: route.identifier, season: route.season, episode: route.episode)
                    .logScreen("sources \(route.identifier) s\(route.season ?? 0)e\(route.episode ?? 0)")
                    .performanceRoute(.title)
            }
            .navigationDestination(for: DownloadRoute.self) { route in
                DownloadDetailsView(entryID: route.id).logScreen("download \(route.id)").performanceRoute(.other)
            }
            .navigationDestination(for: SeasonRoute.self) { route in
                SeriesEpisodesView(route: route).logScreen("season \(route)").performanceRoute(.title)
            }
            .navigationDestination(for: StudioRoute.self) { route in
                StudioView(route: route).logScreen("studio \(route.studio.id)").performanceRoute(.other)
            }
            .navigationDestination(for: AddonCatalogRoute.self) { route in
                AddonCatalogView(route: route)
                    .logScreen("addon-catalog \(route.catalog.id)")
                    .performanceRoute(.other)
            }
            .navigationDestination(for: AddonItemRoute.self) { route in
                AddonDetailView(route: route)
                    .logScreen("addon-item \(route.identity.storageKey)")
                    .performanceRoute(.title)
            }
    }

    /// A debug-level breadcrumb each time this screen appears — on push and again when the viewer comes back
    /// to it — so a device log says where they were when something went wrong. Debug level: only a build
    /// with a log collector pays for it.
    func logScreen(_ name: @autoclosure @escaping () -> String) -> some View {
        onAppear { DenLog.shared.debug(.ui, "screen: \(name())") }
    }
}
