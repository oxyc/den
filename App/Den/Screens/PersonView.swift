import DenKit
import SwiftUI

struct PersonCreditSection: Identifiable, Equatable {
    let id: String
    let title: String
    let entries: [FilmographyEntry]
}

@MainActor
@Observable
final class PersonModel {
    var state: Loadable<(person: Person, filmography: [FilmographyEntry])> = .loading
    /// Precomputed once per load: one lane per meaningful credit role, in display order.
    private(set) var sections: [PersonCreditSection] = []
    private(set) var hasMixedMediaTypes = false
    private(set) var filmographyWithheld = false
    private let id: TMDBID
    private let discovery: any Discovery
    private var hasLoaded = false
    private var generation = 0
    init(id: TMDBID, discovery: any Discovery) {
        self.id = id
        self.discovery = discovery
    }
    func load() async {
        guard !hasLoaded else { return }   // re-entry: keep loaded state instead of refetching
        generation += 1
        let expectedGeneration = generation
        let restricted = discovery.restrictsToEligible
        state = .loading
        do {
            let fetched = try await discovery.person(id)
            guard expectedGeneration == generation, !Task.isCancelled else { return }
            let result = (person: fetched.person,
                          filmography: ContentDiscoveryPreferences.visible(filmography: fetched.filmography))
            filmographyWithheld = restricted || discovery.restrictsToEligible
            hasMixedMediaTypes = MediaTypeFilter.hasChoices(result.filmography.map(\.item.mediaType))
            sections = Self.creditSections(result.filmography, knownFor: result.person.knownForDepartment)
            state = .loaded(result)
            hasLoaded = true
        } catch is CancellationError {
            return
        } catch {
            guard expectedGeneration == generation, !Task.isCancelled else { return }
            // Missing/rejected TMDB key → onboarding empty state, not a dead Retry.
            state = DenErrorCopy.indicatesMissingKey(error) ? .empty : .failed(DenErrorCopy.message(for: error))
        }
    }

    /// Split the provider's broad departments into the roles people look for on a filmography page. Acting and
    /// directing stay broad; Writing is split so screenplay credits do not disappear inside a generic tab.
    static func creditSections(_ films: [FilmographyEntry], knownFor: String?) -> [PersonCreditSection] {
        let grouped = Dictionary(grouping: films, by: section(for:))
        var keys = grouped.keys.sorted { priority($0) < priority($1) }
        if let known = knownFor.flatMap({ prominentSection(for: $0, present: Set(keys)) }),
           let index = keys.firstIndex(of: known), index > 0 {
            keys.move(fromOffsets: IndexSet(integer: index), toOffset: 0)
        }
        return keys.compactMap { key in
            guard let entries = grouped[key] else { return nil }
            return PersonCreditSection(id: key, title: title(for: key),
                                       entries: entries.sorted(by: newestFirst)
                                           .uniqued(by: { $0.item.identifier }))
        }
    }

    private static func section(for entry: FilmographyEntry) -> String {
        let department = entry.department.lowercased()
        let role = entry.role.lowercased()
        if department == "acting" { return "actor" }
        if department == "directing" || role == "director" { return "director" }
        if department == "writing" {
            return role.contains("screenplay") || role.contains("screenwriter") ? "screenwriter" : "writer"
        }
        if department == "production" { return "producer" }
        return "crew"
    }

    private static func prominentSection(for department: String, present: Set<String>) -> String? {
        let candidates: [String]
        switch department.lowercased() {
        case "acting": candidates = ["actor"]
        case "directing": candidates = ["director"]
        case "writing": candidates = ["writer", "screenwriter"]
        case "production": candidates = ["producer"]
        default: candidates = ["crew"]
        }
        return candidates.first(where: present.contains)
    }

    private static func priority(_ key: String) -> Int {
        ["actor", "director", "writer", "screenwriter", "producer", "crew"].firstIndex(of: key) ?? 99
    }

    private static func title(for key: String) -> String {
        switch key {
        case "actor": "Actor"
        case "director": "Director"
        case "writer": "Writer"
        case "screenwriter": "Screenwriter"
        case "producer": "Producer"
        default: "Crew"
        }
    }

    /// TMDB credits can share a year; provider order is not chronology.
    private static func newestFirst(_ lhs: FilmographyEntry, _ rhs: FilmographyEntry) -> Bool {
        let lhsDate = lhs.item.releaseDate ?? .distantPast
        let rhsDate = rhs.item.releaseDate ?? .distantPast
        if lhsDate != rhsDate { return lhsDate > rhsDate }
        if lhs.item.title != rhs.item.title { return lhs.item.title < rhs.item.title }
        if lhs.item.mediaType != rhs.item.mediaType {
            return lhs.item.mediaType.rawValue < rhs.item.mediaType.rawValue
        }
        if lhs.item.tmdbID != rhs.item.tmdbID {
            return lhs.item.tmdbID.rawValue < rhs.item.tmdbID.rawValue
        }
        return lhs.role < rhs.role
    }
}

/// Person / filmography page (a person search result; reached from cast/crew too).
struct PersonView: View {
    let personID: TMDBID
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    @State private var model: PersonModel?
    @State private var mediaFilter: MediaTypeFilter = .all
    /// Windowed cell count (UI-03): build only this many filmography cells up front, growing by a batch as the
    /// tail nears. Off-screen content unloads, so a prolific career remains complete without retaining every card
    /// and image at once. Each role has its own window; changing the media filter resets it.
    @State private var visibleCounts: [String: Int] = [:]
    @State private var biographyExpanded = false
    private static let pageWindow = 20

    var body: some View {
        Group {
            if let model {
                LoadableView(state: model.state,
                             emptyMessage: MetadataOnboarding.message(for: app.activeProfile.mode),
                             emptyActionLabel: MetadataOnboarding.primaryLabel(for: app.activeProfile.mode),
                             emptyAction: {
                                 MetadataOnboarding.primaryAction(for: app.activeProfile.mode, router: router)
                             },
                             secondaryActionLabel: MetadataOnboarding.secondaryLabel(for: app.activeProfile.mode),
                             secondaryAction: {
                                 MetadataOnboarding.secondaryAction(for: app.activeProfile.mode, router: router)
                             },
                             retry: { Task { await model.load() } },
                             content: { value in
                                 content(person: value.person)
                             })
            } else {
                LoadingView()
            }
        }
        .accessibilityIdentifier("person_detail_\(personID.rawValue)")
        .task(id: app.activeProfile.runtimeAuthorityID) {
            let created = PersonModel(id: personID, discovery: app.discovery)
            model = created
            mediaFilter = .all
            visibleCounts = [:]
            biographyExpanded = false
            await created.load()
        }
    }

    private func content(person: Person) -> some View {
        let sections = (model?.sections ?? []).compactMap { section -> PersonCreditSection? in
            let entries = section.entries.filter { mediaFilter.includes($0.item.mediaType) }
            return entries.isEmpty ? nil : PersonCreditSection(id: section.id, title: section.title, entries: entries)
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header(person)

                if model?.hasMixedMediaTypes == true {
                    MediaTypeFilterPicker(selection: $mediaFilter,
                                          accessibilityID: "person_media_tabs", asTabs: true)
                }

                if model?.filmographyWithheld == true {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Filmography isn’t available for this profile.", systemImage: "person.crop.circle.badge.exclamationmark")
                            .font(.headline)
                        Text("Switch to Owner to browse complete person information.")
                            .foregroundStyle(.secondary)
                        Button("Switch to Owner") {
                            MetadataOnboarding.primaryAction(for: app.activeProfile.mode, router: router)
                        }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("person_switch_to_owner")
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("person_filmography_unavailable")
                }

                ForEach(sections) { section in
                    creditSection(section)
                }
            }
            .padding(.horizontal, 60)
            .padding(.vertical, 40)
        }
        .onChange(of: mediaFilter) { _, _ in visibleCounts = [:] }
    }

    private func creditSection(_ section: PersonCreditSection) -> some View {
        let visibleCount = visibleCounts[section.id] ?? Self.pageWindow
        return VStack(alignment: .leading, spacing: 8) {
            Text(AppLocalization.string(section.title, locale: locale))
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding(.leading, 8)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("person_role_\(section.id)")

            // Each role keeps its own window so a prolific acting career does not prevent smaller crew grids
            // from loading independently as they enter the viewport.
            FocusMemoryGrid(items: Array(section.entries.prefix(visibleCount)), itemWidth: 200, itemHeight: 396,
                            unloadOffscreen: true,
                            onReachEnd: {
                                if visibleCount < section.entries.count {
                                    visibleCounts[section.id] = min(
                                        visibleCount + Self.pageWindow, section.entries.count
                                    )
                                }
                            },
                            prefetchURL: {
                                PosterCard.posterURL($0.item, images: app.images, width: 200,
                                                     displayScale: displayScale)
                            },
                            accessibilityID: { $0.item.identifier.posterAccessibilityID },
                            accessibilityLabel: { PosterCard.voiceOverLabel($0.item, score: app.cardScore($0.item)) },
                            onSelect: { router.push($0.item) },
                            content: { entry, focused in
                PosterCard(item: entry.item, images: app.images, width: 200, staticFocus: focused)
                    .environment(app)
            })
            .accessibilityIdentifier("person_grid_\(section.id)")
        }
    }

    private func header(_ person: Person) -> some View {
        HStack(alignment: .top, spacing: 40) {
            HeaderPoster(url: app.images.profile(person.profilePath, .h632), title: person.name, width: 260)
            VStack(alignment: .leading, spacing: 16) {
                Text(person.name).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("person_name")
                if let dept = person.knownForDepartment {
                    Text(dept).font(.headline).foregroundStyle(.secondary)
                }
                // follows-v1: what this person makes next appears on Home's follows row.
                let followKey = Follows.key(.person, personID.rawValue)
                let following = app.preferences.isFollowing(followKey)
                Button {
                    app.preferences.setFollow(followKey, !following)
                } label: {
                    Label(following ? "Following" : "Follow", systemImage: following ? "bell.fill" : "bell")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("person_follow_button")
                if !person.biography.isEmpty {
                    Text(person.biography).font(.body).lineLimit(biographyExpanded ? nil : 6)
                        .frame(maxWidth: 900, alignment: .leading)
                    if person.biography.count > 400 {
                        Button(AppLocalization.string(biographyExpanded ? "Less" : "More", locale: locale)) {
                            biographyExpanded.toggle()
                        }
                            .buttonStyle(.bordered)
                            .accessibilityLabel(Text(biographyExpanded
                                ? AppLocalization.string("Collapse biography", locale: locale)
                                : AppLocalization.string("Show full biography", locale: locale)))
                            .accessibilityAddTraits(biographyExpanded ? .isSelected : [])
                            .accessibilityIdentifier("person_biography_toggle")
                    }
                }
            }
            Spacer()
        }
    }
}
