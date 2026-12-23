import DenKit
import DenLibraryClient
import Observation
import SwiftUI

/// Touch-native editors for the profile-scoped catalog preferences shared with web and TV.
struct MobileContentPreferencesView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    let client: TMDBClient
    @State private var draftHideAnime: Bool?
    @State private var draftHideWatched: Bool?
    @State private var draftMinimumYear: Int?
    @State private var feedback = MobileSettingsOperationFeedback()
    @Environment(\.locale) private var locale

    var body: some View {
        Section("Discovery") {
            NavigationLink("Hidden genres") {
                MobileHiddenGenresView(session: session, library: library, feedback: feedback)
            }
            NavigationLink("Hidden languages") {
                MobileHiddenLanguagesView(session: session, library: library, feedback: feedback)
            }
            Toggle("Hide anime", isOn: hideAnime)
                .accessibilityIdentifier("settings_hide_anime")
            Toggle("Hide watched", isOn: hideWatched)
                .accessibilityIdentifier("settings_hide_watched")
            Picker("Minimum year", selection: minimumYear) {
                Text("Any year").tag(0)
                ForEach([2020, 2010, 2000, 1990, 1980], id: \.self) { year in
                    Text(MobileLocalization.format("%d & newer", locale: locale, year)).tag(year)
                }
            }
            NavigationLink("Ratings shown") {
                MobileRatingSourcesView(session: session, library: library, feedback: feedback)
            }
            NavigationLink("Content warnings") {
                MobileWarningPreferencesView(session: session, library: library, feedback: feedback)
            }
        }
        Section("Availability") {
            NavigationLink {
                MobileRegionView(session: session, library: library, feedback: feedback)
            } label: {
                LabeledContent("Region", value: regionLabel)
            }
            NavigationLink {
                MobileServicesView(session: session, library: library, client: client, feedback: feedback)
            } label: {
                LabeledContent("My services", value: "\(preferences?.servicePicks.count ?? 0)")
            }
        }
        if let profile = session.activeProfile {
            Section {
                LabeledContent(
                    "Profile",
                    value: MobileLocalization.string(
                        profile.role == .owner ? "Owner" : (profile.role == .visitor ? "Visitor" : "Kids"),
                        locale: locale
                    )
                )
                if profile.role == .kid {
                    LabeledContent(
                        "Maximum age",
                        value: profile.policy.maximumAge.map(String.init)
                            ?? MobileLocalization.string("No limit", locale: locale)
                    )
                    LabeledContent(
                        "Unknown ratings",
                        value: MobileLocalization.string(
                            profile.policy.unknownRatings == .allow ? "Allowed" : "Blocked", locale: locale
                        )
                    )
                }
            } header: {
                Text("Content policy")
            } footer: {
                if profile.role == .kid {
                    Text("The Owner controls this profile policy. Mobile cannot weaken it from the Kids profile.")
                }
            }
        } else if let ceiling = preferences?.maturityCeiling {
            Section {
                LabeledContent("Legacy maturity limit", value: ceiling.uppercased())
            } header: {
                Text("Content policy")
            } footer: {
                Text("Change a PIN-protected legacy limit from a linked TV until this household uses profiles.")
            }
        }
        MobileSettingsFailureSection(feedback: feedback)
            .mobileSettingsFeedbackLifecycle(feedback, session: session, library: library)
    }

    private var preferences: PairedPlaybackPreferences? { session.playbackPreferences }
    private var hideAnime: Binding<Bool> {
        optimisticBool(draft: $draftHideAnime, keyPath: \.hideAnime, setter: session.setHideAnime)
    }
    private var hideWatched: Binding<Bool> {
        optimisticBool(draft: $draftHideWatched, keyPath: \.hideWatched, setter: session.setHideWatched)
    }
    private var minimumYear: Binding<Int> {
        Binding(
            get: { draftMinimumYear ?? preferences?.minimumReleaseYear ?? 0 },
            set: { value in
                draftMinimumYear = value
                let ticket = feedback.beginPreference(
                    "discovery.minimumYear", session: session, library: library
                ) { self.minimumYear.wrappedValue = value }
                Task {
                    let saved = await session.setMinimumReleaseYear(value == 0 ? nil : value, from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftMinimumYear, requested: value, saved: saved,
                        authoritative: preferences.map { $0.minimumReleaseYear ?? 0 }
                    )
                    feedback.finishPreference(
                        ticket, saved: !failed, session: session, library: library
                    ) { self.minimumYear.wrappedValue = value }
                }
            }
        )
    }
    private var regionLabel: String {
        guard let code = preferences?.watchRegion else {
            return MobileLocalization.string("Device", locale: locale)
        }
        return locale.localizedString(forRegionCode: code) ?? code
    }
    private func optimisticBool(
        draft: Binding<Bool?>, keyPath: KeyPath<PairedPlaybackPreferences, Bool>,
        setter: @escaping (Bool, LibraryModel) async -> Bool
    ) -> Binding<Bool> {
        Binding(
            get: { draft.wrappedValue ?? preferences?[keyPath: keyPath] ?? false },
            set: { value in
                draft.wrappedValue = value
                let operation = keyPath == \.hideAnime ? "discovery.hideAnime" : "discovery.hideWatched"
                let ticket = feedback.beginPreference(operation, session: session, library: library) {
                    optimisticBool(draft: draft, keyPath: keyPath, setter: setter).wrappedValue = value
                }
                Task {
                    let saved = await setter(value, library)
                    var current = draft.wrappedValue
                    let failed = MobilePreferenceDraft.finish(
                        &current, requested: value, saved: saved,
                        authoritative: preferences.map { $0[keyPath: keyPath] }
                    )
                    draft.wrappedValue = current
                    feedback.finishPreference(
                        ticket, saved: !failed, session: session, library: library
                    ) {
                        optimisticBool(draft: draft, keyPath: keyPath, setter: setter).wrappedValue = value
                    }
                }
            }
        )
    }
}

private struct MobileHiddenGenresView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    let feedback: MobileSettingsOperationFeedback
    @State private var draftValues: Set<Int>?
    var body: some View {
        List {
            Section("Movies") { rows(GenreCatalog.movie) }
            Section("Series") { rows(GenreCatalog.tv) }
        }
        .navigationTitle("Hidden Genres")
        .safeAreaInset(edge: .bottom) { MobileSettingsFailureBanner(feedback: feedback) }
        .mobileSettingsFeedbackLifecycle(feedback, session: session, library: library)
    }
    @ViewBuilder private func rows(_ genres: [Int: String]) -> some View {
        ForEach(genres.sorted { $0.value < $1.value }, id: \.key) { id, name in
            Toggle(name, isOn: toggle(id))
        }
    }
    private func toggle(_ id: Int) -> Binding<Bool> {
        Binding(
            get: { (draftValues ?? Set(session.playbackPreferences?.excludedGenreIDs ?? [])).contains(id) },
            set: { hidden in
                var values = draftValues ?? Set(session.playbackPreferences?.excludedGenreIDs ?? [])
                if hidden { values.insert(id) } else { values.remove(id) }
                draftValues = values
                let ticket = feedback.beginPreference(
                    "discovery.hiddenGenres", session: session, library: library
                ) { toggle(id).wrappedValue = hidden }
                Task {
                    let saved = await session.setExcludedGenreIDs(values.sorted(), from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftValues, requested: values, saved: saved,
                        authoritative: session.playbackPreferences.map { Set($0.excludedGenreIDs) }
                    )
                    feedback.finishPreference(
                        ticket, saved: !failed, session: session, library: library
                    ) { toggle(id).wrappedValue = hidden }
                }
            }
        )
    }
}

private struct MobileHiddenLanguagesView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    let feedback: MobileSettingsOperationFeedback
    @State private var draftValues: Set<String>?
    var body: some View {
        List {
            ForEach(LanguageCatalog.common, id: \.code) { language in
                Toggle(language.name, isOn: toggle(language.code))
            }
        }
        .navigationTitle("Hidden Languages")
        .safeAreaInset(edge: .bottom) { MobileSettingsFailureBanner(feedback: feedback) }
        .mobileSettingsFeedbackLifecycle(feedback, session: session, library: library)
    }
    private func toggle(_ code: String) -> Binding<Bool> {
        Binding(
            get: { (draftValues ?? Set(session.playbackPreferences?.excludedLanguages ?? [])).contains(code) },
            set: { hidden in
                var values = draftValues ?? Set(session.playbackPreferences?.excludedLanguages ?? [])
                if hidden { values.insert(code) } else { values.remove(code) }
                draftValues = values
                let ticket = feedback.beginPreference(
                    "discovery.hiddenLanguages", session: session, library: library
                ) { toggle(code).wrappedValue = hidden }
                Task {
                    let saved = await session.setExcludedLanguages(values.sorted(), from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftValues, requested: values, saved: saved,
                        authoritative: session.playbackPreferences.map { Set($0.excludedLanguages) }
                    )
                    feedback.finishPreference(
                        ticket, saved: !failed, session: session, library: library
                    ) { toggle(code).wrappedValue = hidden }
                }
            }
        )
    }
}

private struct MobileRatingSourcesView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    let feedback: MobileSettingsOperationFeedback
    @State private var draftValues: Set<RatingSource>?
    var body: some View {
        List {
            ForEach(RatingSource.byPriority, id: \.rawValue) { source in
                Toggle(source.displayName, isOn: toggle(source))
            }
        }
        .navigationTitle("Ratings Shown")
        .safeAreaInset(edge: .bottom) { MobileSettingsFailureBanner(feedback: feedback) }
        .mobileSettingsFeedbackLifecycle(feedback, session: session, library: library)
    }
    private func toggle(_ source: RatingSource) -> Binding<Bool> {
        Binding(
            get: {
                (draftValues ?? Set(session.playbackPreferences?.enabledRatingSources ?? RatingSource.byPriority))
                    .contains(source)
            },
            set: { enabled in
                var values = draftValues
                    ?? Set(session.playbackPreferences?.enabledRatingSources ?? RatingSource.byPriority)
                if enabled { values.insert(source) } else { values.remove(source) }
                draftValues = values
                let ticket = feedback.beginPreference(
                    "discovery.ratingSources", session: session, library: library
                ) { toggle(source).wrappedValue = enabled }
                Task {
                    let saved = await session.setEnabledRatingSources(Array(values), from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftValues, requested: values, saved: saved,
                        authoritative: session.playbackPreferences.map { Set($0.enabledRatingSources) }
                    )
                    feedback.finishPreference(
                        ticket, saved: !failed, session: session, library: library
                    ) { toggle(source).wrappedValue = enabled }
                }
            }
        )
    }
}

private struct MobileWarningPreferencesView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    let feedback: MobileSettingsOperationFeedback
    @State private var draftValues: Set<String>?
    var body: some View {
        List {
            Section {
                Text("With none selected, Den shows every confirmed warning. Select categories to narrow the list.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(ContentWarningCatalog.groups) { group in
                Section(group.name) {
                    ForEach(group.categories, id: \.self) { category in
                        Toggle(category, isOn: toggle(category))
                    }
                }
            }
        }
        .navigationTitle("Content Warnings")
        .safeAreaInset(edge: .bottom) { MobileSettingsFailureBanner(feedback: feedback) }
        .mobileSettingsFeedbackLifecycle(feedback, session: session, library: library)
    }
    private func toggle(_ category: String) -> Binding<Bool> {
        Binding(
            get: {
                (draftValues ?? Set(session.playbackPreferences?.shownWarningCategories ?? [])).contains(category)
            },
            set: { shown in
                var values = draftValues ?? Set(session.playbackPreferences?.shownWarningCategories ?? [])
                if shown { values.insert(category) } else { values.remove(category) }
                draftValues = values
                let ticket = feedback.beginPreference(
                    "discovery.warningCategories", session: session, library: library
                ) { toggle(category).wrappedValue = shown }
                Task {
                    let saved = await session.setShownWarningCategories(values.sorted(), from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftValues, requested: values, saved: saved,
                        authoritative: session.playbackPreferences.map { Set($0.shownWarningCategories) }
                    )
                    feedback.finishPreference(
                        ticket, saved: !failed, session: session, library: library
                    ) { toggle(category).wrappedValue = shown }
                }
            }
        )
    }
}

private struct MobileRegionView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    let feedback: MobileSettingsOperationFeedback
    @State private var search = ""
    @State private var draftRegion: MobileOptionalPreference<String>?
    private var regions: [(code: String, name: String)] {
        Locale.Region.isoRegions.compactMap { region in
            let code = region.identifier
            return Locale.current.localizedString(forRegionCode: code).map { (code, $0) }
        }.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.code.contains(search.uppercased()) }
            .sorted { $0.name < $1.name }
    }
    var body: some View {
        List {
            Button { set(nil) } label: { row("Follow this device", selected: selectedRegion == nil) }
            ForEach(regions, id: \.code) { region in
                Button { set(region.code) } label: {
                    row("\(region.name) (\(region.code))", selected: selectedRegion == region.code)
                }
            }
        }
        .searchable(text: $search, prompt: "Country or code")
        .navigationTitle("Availability Region")
        .safeAreaInset(edge: .bottom) { MobileSettingsFailureBanner(feedback: feedback) }
        .mobileSettingsFeedbackLifecycle(feedback, session: session, library: library)
    }
    private func row(_ label: String, selected: Bool) -> some View {
        HStack { Text(label); Spacer(); if selected { Image(systemName: "checkmark") } }
    }
    private var selectedRegion: String? {
        if let draftRegion { return draftRegion.value }
        return session.playbackPreferences?.watchRegion
    }
    private func set(_ code: String?) {
        let requested = MobileOptionalPreference(value: code)
        draftRegion = requested
        let ticket = feedback.beginPreference("availability.region", session: session, library: library) {
            set(code)
        }
        Task {
            let saved = await session.setWatchRegion(code, from: library)
            let failed = MobilePreferenceDraft.finish(
                &draftRegion, requested: requested, saved: saved,
                authoritative: session.playbackPreferences.map { MobileOptionalPreference(value: $0.watchRegion) }
            )
            feedback.finishPreference(ticket, saved: !failed, session: session, library: library) { set(code) }
        }
    }
}

private struct MobileOptionalPreference<Value: Equatable>: Equatable {
    let value: Value?
}

@MainActor @Observable
private final class MobileServicesModel {
    enum Phase { case idle, loading, loaded([WatchService]), failed }
    private(set) var phase: Phase = .idle
    private var generation: UInt64 = 0
    func load(client: TMDBClient, region: String) async {
        generation &+= 1
        let expected = generation
        phase = .loading
        do {
            async let movies = client.watchProviders(mediaType: .movie, region: region)
            async let series = client.watchProviders(mediaType: .tv, region: region)
            let movieCatalog = ServiceCatalog(region: region, services: try await movies)
            let seriesCatalog = ServiceCatalog(region: region, services: try await series)
            guard generation == expected, !Task.isCancelled else { return }
            phase = .loaded(movieCatalog.merging(seriesCatalog)?.services ?? movieCatalog.services)
        } catch is CancellationError {} catch {
            guard generation == expected, !Task.isCancelled else { return }
            phase = .failed
        }
    }
}

private struct MobileServicesView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    let client: TMDBClient
    let feedback: MobileSettingsOperationFeedback
    @State private var model = MobileServicesModel()
    @State private var draftPicks: Set<ServicePick>?
    @Environment(\.locale) private var locale
    private var region: String { session.playbackPreferences?.watchRegion ?? Locale.current.region?.identifier ?? "US" }
    var body: some View {
        List {
            switch model.phase {
            case .idle, .loading: ProgressView("Loading services…")
            case .failed:
                ContentUnavailableView {
                    Label("Services unavailable", systemImage: "wifi.exclamationmark")
                } description: {
                    Text("Check your connection and try loading the service directory again.")
                } actions: {
                    Button("Try Again") { Task { await model.load(client: client, region: region) } }
                        .buttonStyle(.borderedProminent)
                }
            case .loaded(let services):
                Section {
                    ForEach(services) { service in Toggle(service.name, isOn: toggle(service.id)) }
                } footer: {
                    // TMDB's terms require the JustWatch credit on each surface showing availability data.
                    Text(verbatim: AppLocalization.justWatchCredit(locale: locale))
                }
            }
        }
        .navigationTitle("My Services")
        .safeAreaInset(edge: .bottom) { MobileSettingsFailureBanner(feedback: feedback) }
        .task(id: region) { await model.load(client: client, region: region) }
        .mobileSettingsFeedbackLifecycle(feedback, session: session, library: library)
    }
    private func toggle(_ id: Int) -> Binding<Bool> {
        let pick = ServicePick(serviceID: id, country: region)!
        return Binding(
            get: { (draftPicks ?? Set(session.playbackPreferences?.servicePicks ?? [])).contains(pick) },
            set: { selected in
                var values = draftPicks ?? Set(session.playbackPreferences?.servicePicks ?? [])
                if selected { values.insert(pick) } else { values.remove(pick) }
                draftPicks = values
                let ticket = feedback.beginPreference(
                    "availability.servicePicks", session: session, library: library
                ) { toggle(id).wrappedValue = selected }
                Task {
                    let saved = await session.setServicePicks(Array(values), from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftPicks, requested: values, saved: saved,
                        authoritative: session.playbackPreferences.map { Set($0.servicePicks) }
                    )
                    feedback.finishPreference(
                        ticket, saved: !failed, session: session, library: library
                    ) { toggle(id).wrappedValue = selected }
                }
            }
        )
    }
}
