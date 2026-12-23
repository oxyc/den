import DenKit
import Foundation
import Testing
@testable import Den

/// M3-05 — proves the series episode picker loads a season's episodes (series were unwatchable:
/// only a season count showed, no episodes, no playback).
@MainActor
@Suite("SeriesEpisodesModel (M3-05)")
struct SeriesEpisodesTests {
    @Test("loads a season's episodes (AC1)")
    func test_detail_seriesSeasonListsEpisodes() async {
        let model = SeriesEpisodesModel(seriesID: MediaIdentifier(101, .tv), discovery: MockDiscovery())
        await model.load(season: 1)
        guard case .loaded(let episodes) = model.state else { Issue.record("expected .loaded, got \(model.state)"); return }
        #expect(episodes.count == 2)
        #expect(episodes.first?.name == "Mock Pilot")
        #expect(episodes.first?.episodeNumber == 1)
    }

    @Test("a failing discovery → .failed (not a crash)")
    func test_episodes_failed() async {
        let model = SeriesEpisodesModel(seriesID: MediaIdentifier(101, .tv), discovery: FailingDiscovery())
        await model.load(season: 1)
        guard case .failed = model.state else { Issue.record("expected .failed"); return }
    }
}
