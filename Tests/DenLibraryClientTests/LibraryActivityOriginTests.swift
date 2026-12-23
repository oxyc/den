import DenKit
import DenLibraryClient
import Foundation
import Testing

@Suite("Single-producer library and episode activity hooks")
struct LibraryActivityOriginTests {
    @MainActor
    @Test("LibraryModel fires onLocalLibraryActivity only for local mutations, never synced upsertAll")
    func libraryModelLocalVsSynced() async throws {
        let store = InMemoryLibraryStore()
        let library = LibraryModel(store: store)
        var captured: [PendingPush] = []
        library.onLocalLibraryActivity = { pushes in captured.append(contentsOf: pushes) }

        let movie = MediaItem(
            identifier: MediaIdentifier(603, .movie), title: "The Matrix", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8.7, releaseDate: nil
        )
        _ = await library.toggleWatchlist(movie)
        _ = await library.setWatched(movie, watched: true)
        #expect(captured.map(\.kind) == [.list, .watched])

        // Synced replay via upsertAll must never emit local activity again.
        let remote = LibraryRecord(
            id: MediaIdentifier(550, .movie), status: .watched,
            addedAt: Date(timeIntervalSince1970: 10), title: "Fight Club",
            at: Date(timeIntervalSince1970: 10)
        )
        _ = try await store.upsertAll([remote])
        await library.refresh()
        #expect(captured.count == 2)
    }

    @Test("EpisodeLibraryModel fires onLocalEpisodeActivity only for committed local actions, never withheld or merge")
    func episodeLibraryModelLocalVsWithheldAndMerge() async throws {
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "dev-1")
        let collector = EventCollector()
        await episodes.setOnLocalEpisodeActivity { events in
            Task { await collector.append(events) }
        }
        let series = MediaIdentifier(1396, .tv)
        let coord = EpisodeCoord(season: 1, episode: 1)

        // Local setEpisodes with default emitActivity=true emits.
        let emitted = try await episodes.setEpisodes(series, coords: [coord], watched: true)
        #expect(emitted?.count == 1)
        try? await Task.sleep(for: .milliseconds(25))
        #expect(await collector.count() == 1)

        // Withheld setEpisodes (emitActivity: false) and unwatchAllWithheld do NOT emit automatically.
        _ = try await episodes.setEpisodes(
            series, coords: [EpisodeCoord(season: 1, episode: 2)], watched: true, emitActivity: false
        )
        let withheldUnwatch = try await episodes.unwatchAllWithheld(series)
        #expect((withheldUnwatch?.count ?? 0) == 2)
        try? await Task.sleep(for: .milliseconds(25))
        #expect(await collector.count() == 1)

        // Local record with emitActivity=true emits; emitActivity=false (playback) does not.
        let seriesItem = MediaItem(
            identifier: series, title: "Show", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        _ = try await episodes.record(series: seriesItem, season: 1, episode: 4, progress: 1, emitActivity: true)
        _ = try await episodes.record(series: seriesItem, season: 1, episode: 5, progress: 1, emitActivity: false)
        try? await Task.sleep(for: .milliseconds(25))
        #expect(await collector.count() == 2)

        // Synced merge from another device must NEVER emit local activity.
        let remoteState = EpisodeState(
            series: series, season: 1, episode: 3, progress: 1,
            progressAt: Date(), seconds: 2400, playing: false
        )
        _ = await episodes.merge(episodes: [remoteState], extras: [:])
        try? await Task.sleep(for: .milliseconds(25))
        #expect(await collector.count() == 2)
    }
}

private actor EventCollector {
    private var events: [TrackerEvent] = []
    func append(_ batch: [TrackerEvent]) { events.append(contentsOf: batch) }
    func count() -> Int { events.count }
}
