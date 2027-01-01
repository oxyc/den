import DenKit
import SwiftUI

/// Settings — minimal on screen, good defaults, deep options tucked away (SPEC). Four intent-based
/// buckets: Connections (what you authenticate), Playback (your defaults), Content (what you hide/limit),
/// and Advanced (power-user residue). About carries the required attributions.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(CompanionLinks.self) private var companionLinks
    @Environment(\.locale) private var locale
    /// Which row is focused, and the last row focused before a sub-screen was pushed — tvOS doesn't
    /// restore List focus on Menu-pop, so we re-apply it via `.defaultFocus` (focus would otherwise
    /// dump at the top of the list). Every pushable row binds `.focused($focusedRow, equals:)`.
    @FocusState private var focusedRow: SettingsRoute?
    @State private var lastFocusedRow: SettingsRoute?
    @State private var profilesAvailable = false

    /// A Kid's Settings stay behind the Owner PIN until it is entered this session.
    private var locked: Bool {
        router.settingsDecision(for: .audioLanguage) == .holdForKidUnlock
    }

    var body: some View {
        if locked {
            KidSettingsGateView()
        } else {
            settings
        }
    }

    private var settings: some View {
        SettingsScreen("Settings", scrollsHeader: true) {
        Form {
            // The "Settings" title scrolls with the list (like the language/hide sub-screens) instead of
            // staying pinned while rows slide under it.
            Section {} header: { SettingsScrollingHeader("Settings") }
            if router.settingsDecision(for: .servers) == .allow {
                Section("Connections") {
                NavigationLink(value: SettingsRoute.servers) {
                    Label("Jellyfin / Plex servers", systemImage: "server.rack")
                }
                .focused($focusedRow, equals: .servers)
                if router.settingsDecision(for: .simkl) == .allow {
                    ConnectionStatusRow(title: "SIMKL", route: .simkl,
                                        isActive: app.simklAccount.isConnected,
                                        activeText: SimklConnectView.status(
                                            heldRemovals: app.simklAccount.heldRemovals.titles.count
                                        ),
                                        health: app.simklAccount.health, statusID: "simkl_status")
                        .focused($focusedRow, equals: .simkl)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Manage watch-history sync on the web", systemImage: "safari")
                        Text(LocalizedStringKey(
                            "In a browser linked to this household, switch to the Owner profile and open "
                            + "Settings › Connections."
                        ))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let url = TrackerManagementHandoff.url {
                            Text(url.absoluteString)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(Text("Web address: \(url.absoluteString)"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .focusable()
                    .focusEffectDisabled()
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("tracker_management_handoff")
                }
                ConnectionStatusRow(title: "TMDB key", route: .tmdbKey,
                                    isActive: app.hasTMDBKey, inactiveText: "Not set",
                                    health: KeyHealthModel.shared.tmdb, statusID: "tmdb_status")
                    .focused($focusedRow, equals: .tmdbKey)
                ConnectionStatusRow(title: "OMDb key", route: .omdbKey,
                                    isActive: app.hasOMDbKey, inactiveText: "Not set",
                                    health: KeyHealthModel.shared.omdb, statusID: "omdb_status")
                    .focused($focusedRow, equals: .omdbKey)
                ConnectionStatusRow(title: "Content warnings", route: .contentWarningsKey,
                                    isActive: app.hasDoesTheDogDieKey, inactiveText: "Not set",
                                    health: KeyHealthModel.shared.contentWarnings, statusID: "ddd_status")
                    .focused($focusedRow, equals: .contentWarningsKey)
                NavigationLink(value: SettingsRoute.plugins) {
                    LabeledContent {
                        // Plugins offered from a linked phone, waiting for approval.
                        if !app.addonStore.pending.isEmpty { CountBadge(app.addonStore.pending.count) }
                    } label: {
                        Label("Plugins", systemImage: "puzzlepiece.extension")
                    }
                }
                .focused($focusedRow, equals: .plugins)
                NavigationLink(value: SettingsRoute.linkPhone) {
                    LabeledContent {
                        // The shared list once the library has listed any device; until then, this TV's links.
                        let shared = app.libraryDevices?.devices.count ?? 0
                        if shared > 0 {
                            Text(shared == 1 ? "1 device" : "\(shared) devices")
                        } else {
                            Text(companionLinks.isLinked ? "\(companionLinks.incomingDevices.count) linked" : "Not linked")
                        }
                    } label: {
                        Label("Linked devices", systemImage: "iphone")
                    }
                }
                .accessibilityIdentifier("link_phone_link")
                .focused($focusedRow, equals: .linkPhone)
                }
            }

            Section("Playback") {
                NavigationLink(value: SettingsRoute.interfaceLanguage) {
                    LabeledContent {
                        Text(app.preferences.interfaceLanguage.selfName)
                    } label: {
                        Label("Interface language", systemImage: "character.bubble")
                    }
                }
                .accessibilityIdentifier("interface_language_link")
                .focused($focusedRow, equals: .interfaceLanguage)

                NavigationLink(value: SettingsRoute.audioLanguage) {
                    LabeledContent {
                        Text(app.preferences.preferredAudioLanguage
                            .flatMap { LanguageCatalog.name($0) } ?? "Original")
                    } label: {
                        Label("Audio language", systemImage: "speaker.wave.2")
                    }
                }
                .accessibilityIdentifier("audio_language_link")
                .focused($focusedRow, equals: .audioLanguage)

                NavigationLink(value: SettingsRoute.subtitles) {
                    LabeledContent {
                        Text(app.preferences.hasExplicitSubtitlePreference
                            ? (app.preferences.preferredSubtitleLanguage
                                .flatMap { LanguageCatalog.name($0) } ?? "Off")
                            : "Automatic")
                    } label: {
                        Label("Subtitle language", systemImage: "captions.bubble")
                    }
                }
                .accessibilityIdentifier("subtitle_language_link")
                .focused($focusedRow, equals: .subtitles)

                Toggle("Auto-skip intros & credits", isOn: autoSkipBinding)
                    .accessibilityIdentifier("auto_skip_toggle")

                Toggle("Autoplay trailers on detail pages", isOn: autoplayTrailersBinding)
                    .accessibilityIdentifier("autoplay_trailers_toggle")
            }

            Section {
                NavigationLink(value: SettingsRoute.hiddenGenres) {
                    HStack {
                        Label("Hidden genres", systemImage: "eye.slash")
                        Spacer()
                        CountBadge(app.preferences.excludedGenreIDs.count + (app.preferences.hideAnime ? 1 : 0))
                    }
                }
                .accessibilityIdentifier("hidden_genres_link")
                .focused($focusedRow, equals: .hiddenGenres)
                NavigationLink(value: SettingsRoute.hiddenLanguages) {
                    HStack {
                        Label("Hidden languages", systemImage: "globe")
                        Spacer()
                        CountBadge(app.preferences.excludedLanguages.count)
                    }
                }
                .accessibilityIdentifier("hidden_languages_link")
                .focused($focusedRow, equals: .hiddenLanguages)
                // Services and region are this profile's own (profiles-v1 §6), so every profile sets them.
                NavigationLink(value: SettingsRoute.myServices) {
                    HStack {
                        Label("My services", systemImage: "tv.badge.wifi")
                        Spacer()
                        CountBadge(app.preferences.myServicePicks.count)
                    }
                }
                .accessibilityIdentifier("my_services_link")
                .focused($focusedRow, equals: .myServices)
                NavigationLink(value: SettingsRoute.watchRegion) {
                    LabeledContent {
                        Text(WatchRegionView.label(app.preferences.watchRegion))
                    } label: {
                        Label("Region", systemImage: "globe.europe.africa")
                    }
                }
                .accessibilityIdentifier("watch_region_link")
                .focused($focusedRow, equals: .watchRegion)
                NavigationLink(value: SettingsRoute.minYear) {
                    LabeledContent {
                        Text(MinReleaseYearView.label(app.preferences.minReleaseYear))
                    } label: {
                        Label("Minimum year", systemImage: "calendar")
                    }
                }
                .accessibilityIdentifier("min_year_link")
                .focused($focusedRow, equals: .minYear)
                NavigationLink(value: SettingsRoute.warningsShown) {
                    HStack {
                        Label("Content warnings", systemImage: "exclamationmark.triangle")
                        Spacer()
                        CountBadge(app.preferences.shownWarningCategories.count)
                    }
                }
                .accessibilityIdentifier("warnings_shown_link")
                .focused($focusedRow, equals: .warningsShown)
                NavigationLink(value: SettingsRoute.subtitleLanguages) {
                    LabeledContent {
                        Text(app.preferences.shownSubtitleLanguages.isEmpty
                            ? "All" : "\(app.preferences.shownSubtitleLanguages.count)")
                    } label: {
                        Label("Visible subtitle languages", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
                .accessibilityIdentifier("subtitle_languages_shown_link")
                .focused($focusedRow, equals: .subtitleLanguages)
                NavigationLink(value: SettingsRoute.subtitlesPerLanguage) {
                    LabeledContent {
                        Text(app.preferences.maxSubtitlesPerLanguage == 0
                            ? "All" : "\(app.preferences.maxSubtitlesPerLanguage)")
                    } label: {
                        Label("Subtitles per language", systemImage: "number")
                    }
                }
                .accessibilityIdentifier("subtitles_per_language_link")
                .focused($focusedRow, equals: .subtitlesPerLanguage)
                Toggle("Hide watched", isOn: hideWatchedBinding)
                    .accessibilityIdentifier("hide_watched_toggle")
                NavigationLink(value: SettingsRoute.ratingSources) {
                    LabeledContent {
                        Text("\(app.preferences.enabledRatingSources.count) of \(RatingSource.allCases.count)")
                    } label: {
                        Label("Ratings shown", systemImage: "star.leadinghalf.filled")
                    }
                }
                .accessibilityIdentifier("rating_sources_link")
                .focused($focusedRow, equals: .ratingSources)
                if router.settingsDecision(for: .parentalControls) == .allow {
                    NavigationLink(value: SettingsRoute.parentalControls) {
                        Label("Parental controls", systemImage: "lock.shield")
                    }
                    .accessibilityIdentifier("parental_controls_link")
                    .focused($focusedRow, equals: .parentalControls)
                    if profilesAvailable {
                        NavigationLink(value: SettingsRoute.profiles) {
                            Label("Profiles", systemImage: "person.2")
                        }
                        .accessibilityIdentifier("profiles_setup_link")
                        .focused($focusedRow, equals: .profiles)
                    }
                } else if router.settingsDecision(for: .kidPolicy) == .allow {
                    // Opened with the Owner PIN, so the Kid's own Settings may change its limit.
                    NavigationLink(value: SettingsRoute.kidPolicy) {
                        LabeledContent {
                            Text(KidPolicyView.label(app.activeProfile.contentPolicy?.maximumAge, locale: locale))
                        } label: {
                            Label("Age limit", systemImage: "lock.shield")
                        }
                    }
                    .accessibilityIdentifier("kid_policy_link")
                    .focused($focusedRow, equals: .kidPolicy)
                    if router.settingsDecision(for: .addonActivity) == .allow {
                        NavigationLink(value: SettingsRoute.addonActivity) {
                            Label("Activity sharing", systemImage: "arrow.up.forward.app")
                        }
                        .accessibilityIdentifier("kid_addon_activity_link")
                        .focused($focusedRow, equals: .addonActivity)
                    }
                } else {
                    let limit = app.activeProfile.contentPolicy.map { policy in
                        AppLocalization.ageLimitLabel(
                            maximumAge: policy.maximumAge, blocksUnknownRatings: policy.unknownRatings == .block,
                            locale: locale
                        ) + " · Owner managed"
                    } ?? "Managed by Owner"
                    LabeledContent("Age limit", value: limit)
                        .accessibilityIdentifier("profile_content_policy_read_only")
                }
            } header: {
                Text("Content")
            } footer: {
                Text("Hidden genres, languages, and titles are removed from Home, Browse, and Search. "
                     + "Watched titles you hide stay under Watchlist → Watched.")
            }
            if app.activeProfile.mode == .kid {
                EpisodeLimitSection(defaults: app.activeProfile.preferences.storageDefaults)
            }

            if app.activeProfile.mode == .owner {
                Section("Guest access") {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Manage guests on the web", systemImage: "person.badge.plus")
                        Text("In a browser linked to this household, open Settings › Sharing to invite, extend, limit, relink, or revoke a guest.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .focusable()
                    .focusEffectDisabled()
                    .accessibilityIdentifier("guest_management_handoff")
                }
            }

            if router.settingsDecision(for: .advanced) == .allow {
                Section {
                    NavigationLink(value: SettingsRoute.advanced) {
                        Label("Advanced", systemImage: "slider.horizontal.3")
                    }
                    .focused($focusedRow, equals: .advanced)
                }
            }

            Section {
                NavigationLink(value: SettingsRoute.terms) {
                    Label("Terms of Use", systemImage: "doc.text")
                }
                .accessibilityIdentifier("terms_link")
                .focused($focusedRow, equals: .terms)
                NavigationLink(value: SettingsRoute.licences) {
                    Label("Licences", systemImage: "doc.plaintext")
                }
                .accessibilityIdentifier("licences_link")
                .focused($focusedRow, equals: .licences)
                LabeledContent("Version", value: "0.1.0")
                if let format = app.libraryFormat.aboutValue {
                    LabeledContent("Library format", value: format)
                        .accessibilityIdentifier("library_format_row")
                }
                LabeledContent("DenKit", value: DenKit.version)
                // Required attribution (CC-10): the TMDB logo + every source credit,
                // Den's own and the installed addons' (`CreditsText`). This is
                // a FOCUSABLE row rather than a Section `footer:` — a footer below the last focusable row is
                // unreachable on tvOS (the List scrolls by focus, so it can't pass the final focusable element,
                // clipping the footer below the fold). As a focusable row, tvOS scrolls it into view; the logo
                // lives in Assets.xcassets/TMDBLogo (official brand asset from themoviedb.org/about/logos).
                VStack(alignment: .leading, spacing: 12) {
                    Image("TMDBLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(height: 28)
                        .accessibilityLabel("The Movie Database (TMDB)")
                    CreditsText()
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
                .focusable()
                .focusEffectDisabled()
                .listRowBackground(Color.clear)   // no plated "pill" — reads as footer text, not a tappable row
                .accessibilityIdentifier("tmdb_attribution")
            } header: {
                Text("About")
            }
        }
        .task { await refreshProfilesAvailability() }
        .defaultFocus($focusedRow, lastFocusedRow)
        .onChange(of: focusedRow) { _, newValue in
            if let newValue { lastFocusedRow = newValue }   // remember the last focused row for restore-on-pop
        }
        }
        .accessibilityIdentifier("tab_settings")
    }

    private func refreshProfilesAvailability() async {
        profilesAvailable = app.activeProfile.mode == .owner && app.makeProfilesSetupService() != nil
    }

    private var autoSkipBinding: Binding<Bool> {
        Binding(get: { app.preferences.autoSkipSegments }, set: { app.preferences.setAutoSkipSegments($0) })
    }

    private var autoplayTrailersBinding: Binding<Bool> {
        Binding(get: { app.preferences.autoplayTrailers }, set: { app.preferences.setAutoplayTrailers($0) })
    }

    private var hideWatchedBinding: Binding<Bool> {
        Binding(get: { app.preferences.hideWatched }, set: { app.preferences.setHideWatched($0) })
    }

}
