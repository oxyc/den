import Foundation
import Testing
@testable import DenKit

/// The judgement calls in TMDB's wire mapping: which filmography entries are a person's work rather than a
/// talk-show chair, how notable each is, and which streaming services a title is actually on.
@Suite("TMDB wire: credits and providers")
struct TMDBWireCreditsTests {
    private func credit(id: Int = 1, mediaType: String = "movie", title: String? = "Title",
                        name: String? = nil, voteAverage: Double? = 7, voteCount: Int? = 100,
                        popularity: Double? = 9, episodeCount: Int? = nil,
                        releaseDate: String? = "2020-01-02", firstAirDate: String? = nil,
                        character: String? = nil, job: String? = nil,
                        department: String? = nil) -> TMDBWire.CombinedCreditDTO {
        TMDBWire.CombinedCreditDTO(id: TMDBID(id), mediaType: mediaType, title: title, name: name,
                                   overview: "overview", posterPath: "/p.jpg", backdropPath: nil,
                                   voteAverage: voteAverage, voteCount: voteCount, popularity: popularity,
                                   episodeCount: episodeCount, releaseDate: releaseDate,
                                   firstAirDate: firstAirDate, character: character, job: job,
                                   department: department)
    }

    /// Popularity alone let a popular TITLE with a minor role outrank iconic films, so vote_count is folded in.
    @Test("notability is the geometric mean of popularity and vote count")
    func test_notability() {
        #expect(credit(voteCount: 100, popularity: 9).notability == 30)
        // No vote count is not zero notability: the count floors at 1 so popularity still ranks.
        #expect(credit(voteCount: nil, popularity: 9).notability == 3)
        #expect(credit(voteCount: 0, popularity: 9).notability == 3, "a zero count floors the same way")
        #expect(credit(voteCount: 100, popularity: nil).notability == 0, "nothing trending, nothing to rank")
    }

    @Test("a Self credit in any of its spellings is a chair, not a role")
    func test_isSelfOrGuestSpot_byCharacter() {
        for role in ["Self", "self", "Self - Host", "Self-Presenter", "Himself", "Herself", "Themselves"] {
            #expect(credit(character: role).isSelfOrGuestSpot, "\(role) is an appearance, not a part")
        }
        #expect(!credit(character: "Selfridge").isSelfOrGuestSpot, "a name that merely starts with self is a part")
        #expect(!credit(character: "Ellen Ripley").isSelfOrGuestSpot)
        #expect(!credit(character: nil).isSelfOrGuestSpot, "crew credits carry no character at all")
    }

    @Test("a one-or-two episode television credit is a guest spot; three is a part")
    func test_isSelfOrGuestSpot_byEpisodeCount() {
        #expect(credit(mediaType: "tv", episodeCount: 1, character: "Doctor").isSelfOrGuestSpot)
        #expect(credit(mediaType: "tv", episodeCount: 2, character: "Doctor").isSelfOrGuestSpot)
        #expect(!credit(mediaType: "tv", episodeCount: 3, character: "Doctor").isSelfOrGuestSpot)
        #expect(!credit(mediaType: "tv", episodeCount: nil, character: "Doctor").isSelfOrGuestSpot)
        // The episode rule is television's: a film with an episode count is still a film.
        #expect(!credit(mediaType: "movie", episodeCount: 1, character: "Doctor").isSelfOrGuestSpot)
    }

    @Test("a film credit takes its title and release date; a television one takes name and first air date")
    func test_toEntry_perMediaType() throws {
        let film = try #require(credit(title: "Alien", character: "Ripley").toEntry())
        #expect(film.item.identifier.mediaType == .movie)
        #expect(film.item.title == "Alien")
        #expect(film.role == "Ripley")
        #expect(film.department == "Acting", "a character means acting, whatever the department says")

        let show = try #require(credit(mediaType: "tv", title: nil, name: "Severance",
                                       releaseDate: nil, firstAirDate: "2022-02-18",
                                       character: "Mark").toEntry())
        #expect(show.item.identifier.mediaType == .tv)
        #expect(show.item.title == "Severance")
    }

    @Test("a crew credit keeps its department, and falls back to Crew")
    func test_toEntry_crew() throws {
        let known = try #require(credit(job: "Director", department: "Directing").toEntry())
        #expect(known.role == "Director")
        #expect(known.department == "Directing")

        let unknown = try #require(credit(job: "Runner", department: nil).toEntry())
        #expect(unknown.department == "Crew", "an unnamed department is still crew work")

        let anonymous = try #require(credit(job: nil, department: "Sound").toEntry())
        #expect(anonymous.role.isEmpty, "no character and no job leaves the role blank rather than guessing")
    }

    @Test("a credit that is neither film nor television is dropped")
    func test_toEntry_unknownMediaType() {
        #expect(credit(mediaType: "person").toEntry() == nil)
        #expect(credit(mediaType: "").toEntry() == nil)
    }

    private func provider(_ id: Int, _ name: String,
                          _ priority: Int?) -> TMDBWire.WatchProvidersAppend.Provider {
        .init(providerId: id, providerName: name, logoPath: "/l.jpg", displayPriority: priority)
    }

    private func providers(_ entries: [TMDBWire.WatchProvidersAppend.Provider],
                           region: String) -> TMDBWire.WatchProvidersAppend {
        TMDBWire.WatchProvidersAppend(results: [region: .init(flatrate: entries)])
    }

    @Test("providers come back in display order, one entry per service")
    func test_pickWatchProviders() {
        let append = providers([provider(8, "Netflix", 3), provider(1899, "Max", 1),
                                provider(0, "Netflix Standard with Ads", 9)], region: "FI")
        let picked = TMDBWire.pickWatchProviders(append, region: "FI")
        #expect(picked.map(\.name) == ["Max", "Netflix"], "the ad tier collapses into Netflix")
        #expect(picked.map(\.id) == [1899, 8], "and the surviving entry is the primary tier, not the variant")
        #expect(picked.first { $0.id == 8 }?.variantIDs == [0],
                "the exact handoff retains ids for titles available only through a collapsed variant")
    }

    @Test("a service with no display priority sorts last rather than first")
    func test_pickWatchProviders_missingPriority() {
        let append = providers([provider(1, "Unranked", nil), provider(2, "Ranked", 5)], region: "US")
        #expect(TMDBWire.pickWatchProviders(append, region: "US").map(\.name) == ["Ranked", "Unranked"])
    }

    /// Region-specific by design: "on Netflix" in one country need not hold in another, so an absent region is
    /// empty rather than quietly answered with another country's list.
    @Test("no append, no region, or an unlisted region yields nothing")
    func test_pickWatchProviders_absentRegion() {
        let append = providers([provider(8, "Netflix", 1)], region: "FI")
        #expect(TMDBWire.pickWatchProviders(append, region: "SE").isEmpty)
        #expect(TMDBWire.pickWatchProviders(append, region: nil).isEmpty)
        #expect(TMDBWire.pickWatchProviders(nil, region: "FI").isEmpty)
        #expect(TMDBWire.pickWatchProviders(append, region: "fi").map(\.name) == ["Netflix"],
                "the region is matched case-insensitively")
    }

    @Test("a region listed with no subscription tier yields nothing")
    func test_pickWatchProviders_noFlatrate() {
        let append = TMDBWire.WatchProvidersAppend(results: ["FI": .init(flatrate: nil)])
        #expect(TMDBWire.pickWatchProviders(append, region: "FI").isEmpty)
    }
}
