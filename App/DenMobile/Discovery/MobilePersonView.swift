import DenKit
import DenLibraryClient
import SwiftUI

struct MobilePersonCreditSection: Identifiable, Equatable {
    let id: String
    let title: String
    let entries: [FilmographyEntry]
}

enum MobilePersonMediaFilter: String, CaseIterable, Hashable {
    case all = "All"
    case movies = "Movies"
    case series = "Series"

    func includes(_ type: MediaType) -> Bool {
        switch self {
        case .all: true
        case .movies: type == .movie
        case .series: type == .tv
        }
    }
}

/// A deterministic role and chronology projection shared by the iPhone and iPad presentations.
enum MobilePersonFilmography {
    static func sections(_ credits: [FilmographyEntry], knownFor: String?) -> [MobilePersonCreditSection] {
        let grouped = Dictionary(grouping: credits, by: roleKey)
        var keys = grouped.keys.sorted { priority($0) < priority($1) }
        if let prominent = knownFor.flatMap({ prominentRole($0, present: Set(keys)) }),
           let index = keys.firstIndex(of: prominent), index > 0 {
            keys.move(fromOffsets: IndexSet(integer: index), toOffset: 0)
        }
        return keys.compactMap { key in
            guard let values = grouped[key] else { return nil }
            return MobilePersonCreditSection(
                id: key, title: roleTitle(key),
                entries: values.sorted(by: newestFirst).uniqued(by: { $0.item.identifier })
            )
        }
    }

    private static func roleKey(_ entry: FilmographyEntry) -> String {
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

    private static func prominentRole(_ department: String, present: Set<String>) -> String? {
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

    private static func roleTitle(_ key: String) -> String {
        switch key {
        case "actor": "Actor"
        case "director": "Director"
        case "writer": "Writer"
        case "screenwriter": "Screenwriter"
        case "producer": "Producer"
        default: "Crew"
        }
    }

    private static func newestFirst(_ lhs: FilmographyEntry, _ rhs: FilmographyEntry) -> Bool {
        let left = lhs.item.releaseDate ?? .distantPast
        let right = rhs.item.releaseDate ?? .distantPast
        if left != right { return left > right }
        if lhs.item.title != rhs.item.title { return lhs.item.title < rhs.item.title }
        if lhs.item.mediaType != rhs.item.mediaType {
            return lhs.item.mediaType.rawValue < rhs.item.mediaType.rawValue
        }
        return lhs.item.tmdbID.rawValue < rhs.item.tmdbID.rawValue
    }
}

/// Native touch presentation for the shared TMDB person and filmography APIs.
struct MobilePersonView: View {
    let personID: TMDBID
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var phase: Phase = .loading
    @State private var retry = 0
    @State private var publicationFence = MobilePresentationPublicationFence()
    @State private var requestGate = MobilePresentationRequestGate()
    @State private var mediaFilter: MobilePersonMediaFilter = .all
    @State private var biographyExpanded = false
    @State private var visibleCounts: [String: Int] = [:]
    /// From the load starting to the filmography's first window on screen.
    @State private var settledSpan: Perf.Span?

    private static let pageWindow = 20

    private enum Phase {
        case loading
        case loaded(Person, [FilmographyEntry])
        case failed(DenErrorCause)
        case authorityLost
    }

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView("Loading person…")
            case .authorityLost:
                ContentUnavailableView(
                    "Profile changed", systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("Return to the current profile before opening this person again.")
                )
            case .failed(let cause):
                ContentUnavailableView {
                    Label("Couldn’t load this person", systemImage: "wifi.exclamationmark")
                } description: {
                    DenErrorCauseText(cause)
                } actions: {
                    Button("Try Again") { retry &+= 1 }.buttonStyle(.borderedProminent)
                }
            case .loaded(let person, let credits):
                content(person, credits: credits)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MobileTheme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: PresentationRequest(value: request, active: presentationActivity.allowsWork)) {
            let submittedRequest = request
            guard requestGate.admit(
                lane: "person", key: submittedRequest, activity: presentationActivity
            ) else {
                if !presentationActivity.allowsWork { publicationFence.invalidate() }
                return
            }
            var didComplete = false
            defer {
                if !didComplete { requestGate.abandon(lane: "person", key: submittedRequest) }
            }
            let completed = await load()
            guard completed, !Task.isCancelled, presentationActivity.allowsWork else { return }
            requestGate.complete(lane: "person", key: submittedRequest)
            didComplete = true
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            guard !active else { return }
            requestGate.suspend(lane: "person", key: request)
            publicationFence.invalidate()
        }
        .onDisappear {
            requestGate.suspend(lane: "person", key: request)
            publicationFence.invalidate()
            settledSpan.map(Perf.discard)
            settledSpan = nil
        }
        .onChange(of: mediaFilter) { _, _ in visibleCounts = [:] }
        .performanceRoute(.person)
    }

    private var request: Request { Request(personID: personID, retry: retry) }

    private var title: String {
        if case .loaded(let person, _) = phase { return person.name }
        return MobileLocalization.string("Person", locale: locale)
    }

    private func content(_ person: Person, credits: [FilmographyEntry]) -> some View {
        let sections = MobilePersonFilmography.sections(credits, knownFor: person.knownForDepartment)
        return ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 24) { portrait(person); biography(person) }
                    VStack(alignment: .leading, spacing: 18) { portrait(person); biography(person) }
                }
                if !sections.isEmpty {
                    Text("Filmography").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if Set(credits.map { $0.item.mediaType }).count > 1 { mediaPicker }
                    ForEach(sections) { section in creditSection(section) }
                }
            }
            .padding(horizontalSizeClass == .regular ? 28 : 16)
        }
        .mobileScrollRestoration("vertical")
        .mobileScrollNamespace("person:\(context.authority):\(person.id.rawValue)")
        .onAppear {
            guard let settledSpan else { return }
            Perf.end(settledSpan, "\(sections.count) role section(s)")
            self.settledSpan = nil
        }
    }

    private var mediaPicker: some View {
        MobileValueTabs(
            selection: $mediaFilter, values: MobilePersonMediaFilter.allCases,
            accessibilityLabel: MobileLocalization.string("Show in filmography", locale: locale),
            accessibilityID: "mobile_person_media_filter",
            title: { MobileLocalization.string($0.rawValue, locale: locale) },
            valueID: { $0.rawValue.lowercased() }
        )
        .frame(maxWidth: 460)
    }

    @ViewBuilder private func creditSection(_ section: MobilePersonCreditSection) -> some View {
        let filtered = section.entries.filter { mediaFilter.includes($0.item.mediaType) }
        if !filtered.isEmpty {
            let count = min(visibleCounts[section.id] ?? Self.pageWindow, filtered.count)
            let visible = Array(filtered.prefix(count))
            VStack(alignment: .leading, spacing: 12) {
                Text(MobileLocalization.string(section.title, locale: locale))
                    .font(.headline).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("mobile_person_role_\(section.id)")
                MobileWindowedLazyVGrid(
                    visible, id: { $0.id }, columns: MobilePosterGridLayout.columns(horizontalSizeClass),
                    alignment: .leading, spacing: 24,
                    content: { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            MobilePosterCard(
                                state: state, library: library, item: entry.item,
                                allowsDiscovery: true, context: context, width: nil
                            )
                            Text(entry.role).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        .onAppear {
                            guard entry.id == visible.last?.id, count < filtered.count else { return }
                            visibleCounts[section.id] = min(count + Self.pageWindow, filtered.count)
                        }
                    }, placeholder: { _ in
                        VStack(alignment: .leading, spacing: 6) {
                            MobilePosterGridPlaceholder()
                            Color.clear.frame(height: 32)
                        }
                        .hidden()
                    }
                )
            }
        }
    }

    private func portrait(_ person: Person) -> some View {
        let size: CGFloat = horizontalSizeClass == .regular ? 220 : 150
        return MobileArtwork(url: TMDBImage().profile(person.profilePath, .h632), title: person.name)
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityLabel(MobileLocalization.format("Portrait of %@", locale: locale, person.name))
    }

    private func biography(_ person: Person) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(person.name).font(.largeTitle.bold())
            let facts = [person.knownForDepartment, person.placeOfBirth].compactMap { $0 }.filter { !$0.isEmpty }
            if !facts.isEmpty { Text(facts.joined(separator: " • ")).foregroundStyle(.secondary) }
            // follows-v1: what this person makes next appears on Home's follows row.
            if let session = state.pairedLibrarySession, let preferences = session.playbackPreferences {
                let key = Follows.key(.person, personID.rawValue)
                let following = preferences.follows[key] != nil
                Button {
                    Task { await session.setFollow(key, !following, from: library) }
                } label: {
                    Label("Follow", systemImage: following ? "bell.fill" : "bell")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(following ? "Unfollow" : "Follow")
                .accessibilityIdentifier("mobile_person_follow")
            }
            if !person.biography.isEmpty {
                Text(person.biography).lineSpacing(4).lineLimit(biographyExpanded ? nil : 6)
                if person.biography.count > 400 {
                    Button(MobileLocalization.string(biographyExpanded ? "Less" : "More", locale: locale)) {
                        biographyExpanded.toggle()
                    }
                        .buttonStyle(.plain).foregroundStyle(MobileTheme.accent)
                        .accessibilityIdentifier("mobile_person_biography_toggle")
                }
            }
        }
        .frame(maxWidth: 700, alignment: .leading)
    }

    private func load() async -> Bool {
        guard let publication = publicationFence.begin(presentationActivity) else { return false }
        guard context.isCurrent(in: state, library: library) else {
            publish(.authorityLost)
            return true
        }
        MobilePresentationWorkAudit.record(.resolve, surface: "person")
        phase = .loading
        var firstContent: Perf.Span? = Perf.begin("person: first content")
        defer { firstContent.map(Perf.discard) }
        settledSpan.map(Perf.discard)
        settledSpan = Perf.begin("person: settled")
        do {
            async let person = state.discoveryClient.person(personID)
            async let credits = state.discoveryClient.filmography(personID)
            let value = try await (person, credits)
            guard publicationFence.accepts(publication, activity: presentationActivity) else { return false }
            guard context.isCurrent(in: state, library: library) else {
                publish(.authorityLost)
                return true
            }
            let visible = ContentDiscoveryPreferences.visible(filmography: value.1)
            publish(.loaded(value.0, visible))
            if let span = firstContent { Perf.end(span, "\(visible.count) credit(s)") }
            ScreenMetrics.completeTransition(for: .person, detail: "\(visible.count) credit(s)")
            firstContent = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard publicationFence.accepts(publication, activity: presentationActivity) else { return false }
            publish(context.isCurrent(in: state, library: library) ? .failed(DenErrorCopy.cause(of: error)) : .authorityLost)
            if let span = firstContent { Perf.end(span, "failed") }
            ScreenMetrics.completeTransition(for: .person, detail: "failed")
            firstContent = nil
            if let span = settledSpan { Perf.end(span, "failed") }
            settledSpan = nil
            return true
        }
    }

    private func publish(_ value: Phase) {
        phase = value
        MobilePresentationWorkAudit.record(.publish, surface: "person")
    }

    private struct Request: Hashable {
        let personID: TMDBID
        let retry: Int
    }

    private struct PresentationRequest: Hashable {
        let value: Request
        let active: Bool
    }
}
