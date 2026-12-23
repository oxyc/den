import Testing
@testable import DenKit

@Suite("Episode overview cleanup")
struct EpisodeOverviewTests {
    private func ep(name: String, overview: String) -> Episode {
        Episode(id: TMDBID(1), episodeNumber: 3, seasonNumber: 1, name: name, overview: overview,
                stillPath: nil, airDate: nil, runtime: 30, voteAverage: 0)
    }

    @Test("strips a redundant season/minisode label prefix")
    func test_stripsLabelPrefix() {
        #expect(ep(name: "Minisode 3", overview: "Season 1 Minisode 3: Combo deals at the store.")
            .cleanedOverview == "Combo deals at the store.")
        #expect(ep(name: "Pilot", overview: "Season 1 Episode 1: Walt cooks.")
            .cleanedOverview == "Walt cooks.")
    }

    @Test("leaves a normal description untouched")
    func test_keepsNormalOverview() {
        #expect(ep(name: "Pilot", overview: "Walt makes a fateful decision.")
            .cleanedOverview == "Walt makes a fateful decision.")
        // Dialogue with a colon must not be treated as a label.
        #expect(ep(name: "Pilot", overview: "Jesse: yo, Mr. White.")
            .cleanedOverview == "Jesse: yo, Mr. White.")
    }

    @Test("falls back to the original when stripping would empty it")
    func test_keepsWhenEmptyAfterStrip() {
        #expect(ep(name: "Special", overview: "Special:").cleanedOverview == "Special:")
    }
}
