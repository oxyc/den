import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Person chronology")
struct PersonChronologyTests {
    private func entry(_ id: Int, _ title: String, _ date: String?, role: String = "Actor",
                       department: String = "Acting") -> FilmographyEntry {
        FilmographyEntry(
            item: MediaItem(
                identifier: MediaIdentifier(id, .movie), title: title, overview: "",
                posterPath: nil, backdropPath: nil, voteAverage: 0,
                releaseDate: date.flatMap(TMDBDate.parse)
            ),
            role: role,
            department: department
        )
    }

    @Test("same-year credits use the complete release date, with unknown dates last")
    func completeDateOrder() {
        let entries = [
            entry(101, "Crime 101", "2026-02-13"),
            entry(102, "Being Heumann", "2026-06-01"),
            entry(104, "Alpha tie", "2026-06-01", role: "Second role"),
            entry(104, "Alpha tie", "2026-06-01", role: "First role"),
            entry(105, "No date B", nil),
            entry(103, "No date A", nil),
            entry(101, "Crime 101", "2026-02-13", role: "Director", department: "Directing"),
        ]
        let sections = PersonModel.creditSections(entries, knownFor: nil)
        let acting = sections.first { $0.id == "actor" }
        let directing = sections.first { $0.id == "director" }

        #expect(acting?.entries.map(\.item.title) == [
            "Alpha tie", "Being Heumann", "Crime 101", "No date A", "No date B",
        ])
        #expect(acting?.entries.first?.role == "First role")
        #expect(directing?.entries.map(\.item.title) == ["Crime 101"])
    }

    @Test("media lanes contain only their own type and retain department ordering")
    func mediaLanes() {
        let credits = [
            entry(1, "Movie", "2025-01-01"),
            FilmographyEntry(
                item: MediaItem(identifier: MediaIdentifier(2, .tv), title: "Series", overview: "",
                                posterPath: nil, backdropPath: nil, voteAverage: 0,
                                releaseDate: TMDBDate.parse("2024-01-01")),
                role: "Director", department: "Directing"
            ),
        ]

        let sections = PersonModel.creditSections(credits, knownFor: "Directing")
        #expect(sections.map(\.title) == ["Director", "Actor"])
        #expect(sections.first?.entries.map(\.item.title) == ["Series"])
        #expect(sections.last?.entries.map(\.item.title) == ["Movie"])
    }

    @Test("writing credits distinguish writers from screenwriters and leave other work to crew")
    func roleSections() {
        let credits = [
            entry(1, "Writer", "2025-01-01", role: "Writer", department: "Writing"),
            entry(2, "Screenplay", "2024-01-01", role: "Screenplay", department: "Writing"),
            entry(3, "Producer", "2023-01-01", role: "Executive Producer", department: "Production"),
            entry(4, "Composer", "2022-01-01", role: "Original Music Composer", department: "Sound"),
        ]

        #expect(PersonModel.creditSections(credits, knownFor: nil).map(\.title)
                == ["Writer", "Screenwriter", "Producer", "Crew"])
    }

    @Test("missing credentials onboard while an ordinary Person outage remains retryable")
    func failureClassification() async {
        let missing = PersonModel(id: TMDBID(7), discovery: MockDiscovery(personFailure: .missingAPIKey))
        await missing.load()
        if case .empty = missing.state {} else {
            Issue.record("a missing key must use metadata onboarding")
        }

        let outage = PersonModel(
            id: TMDBID(7), discovery: MockDiscovery(personFailure: .transport("controlled outage"))
        )
        await outage.load()
        if case .failed(let message) = outage.state {
            #expect(message == "Couldn’t reach TMDB. Check your connection.")
        } else {
            Issue.record("an ordinary outage must retain Retry")
        }
    }

    @Test("restricted person detail marks filmography unavailable instead of claiming empty success")
    func restrictedFilmographyIsWithheld() async {
        let restricted = PolicyGatedDiscovery(
            base: MockDiscovery(),
            policy: AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block,
                                                       kidAudience: .child))
        )
        let model = PersonModel(id: TMDBID(900), discovery: restricted)
        await model.load()
        #expect(model.filmographyWithheld)
        #expect(model.sections.isEmpty)
    }

    @Test("metadata recovery opens Owner Settings or hands a restricted profile to the switcher")
    func recoveryRespectsLiveRole() {
        let router = Router()

        #expect(MetadataOnboarding.primaryLabel(for: .kid) == "Switch to Owner")
        #expect(MetadataOnboarding.secondaryLabel(for: .kid) == nil)
        MetadataOnboarding.primaryAction(for: .kid, router: router)
        #expect(router.selection == Router.profilesTag)
        #expect(router.settingsPath.isEmpty)

        router.selection = AppTab.home.rawValue
        #expect(MetadataOnboarding.primaryLabel(for: .visitor) == "Switch to Owner")
        #expect(MetadataOnboarding.secondaryLabel(for: .visitor) == nil)
        MetadataOnboarding.primaryAction(for: .visitor, router: router)
        #expect(router.selection == Router.profilesTag)
        #expect(router.settingsPath.isEmpty)

        router.setSettingsAuthority(.init(
            runtimeAuthorityID: "person-chronology-owner", mode: .owner,
            isPersistentKid: false, kidSettingsAuthorized: true
        ))
        MetadataOnboarding.primaryAction(for: .owner, router: router)
        #expect(router.selection == Router.settingsTag)
        #expect(!router.settingsPath.isEmpty)
    }
}
