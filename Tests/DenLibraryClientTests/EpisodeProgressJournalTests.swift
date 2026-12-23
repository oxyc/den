@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// Playback saves an episode's position every 30 s. Only a save den-core can turn into a tracker command is
/// tracker intent; journalling every one kept ~90 undeliverable events per episode watched, forever.
@Suite("Episode progress journal")
struct EpisodeProgressJournalTests {
    private let id = MediaIdentifier(1_393, .tv)
    private let device = "0000000000000001"

    @Test("part-way playback saves journal nothing; the save that crosses into watched does")
    func progressTicksJournalNothing() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
        for tick in 1...80 {
            #expect(try await model.record(series: item(), season: 1, episode: 1, progress: Double(tick) / 100,
                                           seconds: Double(tick) * 30, playing: true,
                                           at: Date(timeIntervalSince1970: Double(100 + tick * 30))))
        }
        #expect(try await model.trackerEvents().isEmpty, "80 part-way saves are not tracker intent")
        #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 0.95, seconds: 2_850,
                                       playing: true, at: Date(timeIntervalSince1970: 5_000)))
        let events = try await model.trackerEvents()
        #expect(events.count == 1)
        #expect(try events.flatMap { try $0.pushes(current: $0.after) }.map(\.kind) == [.watched])
    }

    @Test("opening a store drops the part-way saves it journalled before, keeping deliverable events")
    func openPrunesInertBacklog() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-episode-journal-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let model = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(try await model.record(series: item(), season: 1, episode: 1, progress: 1,
                                       at: Date(timeIntervalSince1970: 100)))
        let watched = try #require(try await model.trackerEvents().first)
        // The backlog an earlier build left: one event per part-way save of episode 2, and no marker.
        let table = try KeyValueTable(path: url.path, table: EpisodeLibraryModel.tableName, tracksRevision: true)
        try table.apply(put: [], delete: ["inert-events-pruned"])
        var prior = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: id.id.rawValue), season: 1, episode: 2,
                               progress: WireProgress(value: 0, at: .zero, viewing: 0))
        for tick in 1...5 {
            let at = WireStamp(t: Int64(200_000 + tick * 30_000), c: 0, d: device)
            let after = EpisodeRow(schema: 2, title: prior.title, season: 1, episode: 2,
                                   progress: WireProgress(value: Double(tick) / 10, at: at, viewing: 0))
            let event = try #require(try TrackerEvent.capture(before: .episode(prior), after: .episode(after), at: at))
            try table.apply(put: [("event:\(event.id)", try JSONEncoder().encode(event))])
            prior = after
        }
        #expect(try table.readAll().keys.filter { $0.hasPrefix("event:") }.count == 6)

        let reopened = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(try await reopened.trackerEvents().map(\.id) == [watched.id])
        #expect(try table.readAll().keys.filter { $0.hasPrefix("event:") } == ["event:\(watched.id)"])
        let again = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(try await again.trackerEvents().map(\.id) == [watched.id])
    }

    private func item() -> MediaItem {
        MediaItem(identifier: id, title: "The Office", overview: "", posterPath: nil, backdropPath: nil,
                  voteAverage: 8.6, releaseDate: nil, originalLanguage: "en")
    }
}
