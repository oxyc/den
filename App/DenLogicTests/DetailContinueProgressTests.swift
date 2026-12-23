import DenKit
import Testing
@testable import Den

@MainActor
@Suite("Detail Continue progress")
struct DetailContinueProgressTests {
    @Test("a resumed episode keeps its own fraction instead of becoming whole-series progress")
    func resumedEpisodeMatchesEpisodeList() {
        let target = ContinueTarget(episode: EpisodeCoord(season: 1, episode: 1),
                                    resumeFraction: 0.4, kind: .resume)

        #expect(DetailView.seriesContinueProgress(target) == 0.4)
    }

    @Test("the display projection contains malformed persisted fractions")
    func clampsFraction() {
        let over = ContinueTarget(episode: EpisodeCoord(season: 1, episode: 1),
                                  resumeFraction: 1.2, kind: .resume)
        let under = ContinueTarget(episode: EpisodeCoord(season: 1, episode: 1),
                                   resumeFraction: -0.2, kind: .resume)

        #expect(DetailView.seriesContinueProgress(over) == 1)
        #expect(DetailView.seriesContinueProgress(under) == 0)
    }
}
