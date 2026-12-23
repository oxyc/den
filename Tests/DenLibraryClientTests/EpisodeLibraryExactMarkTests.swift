@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// The operations the tvOS episode store reaches the shared model through: exact-episode marks, a tracker's bare
/// watched bits, display alone, per-series records, a two-store rollback, the record log's cached states, the one-time
/// import of the store tvOS kept before, and the main-actor executor its synchronous reads rely on.
@Suite("Episode library: exact marks, tracker bits, rollback and import")
struct EpisodeLibraryExactMarkTests {
    private let id = MediaIdentifier(1_393, .tv)

    private func item() -> MediaItem {
        MediaItem(identifier: id, title: "The Office", overview: "", posterPath: "/o.jpg", backdropPath: nil,
                  voteAverage: 8.6, releaseDate: nil)
    }

    private func detail() -> MediaDetail {
        MediaDetail(identifier: id, title: "The Office", overview: "", tagline: nil, posterPath: nil,
                    backdropPath: nil, voteAverage: 8.6, releaseDate: nil, genres: [], runtime: 24,
                    status: "Ended", homepage: nil,
                    seasons: [Season(id: TMDBID(11), seasonNumber: 1, name: "Season 1", overview: "",
                                     posterPath: nil, episodeCount: 3, airDate: nil)],
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: 3))
    }

    private func coords(_ episodes: ClosedRange<Int>) -> [EpisodeCoord] {
        episodes.map { EpisodeCoord(season: 1, episode: $0) }
    }

    /// The defect tvOS had of its own: an exact-episode mark stamped `asOf ?? now()` tied a reset made in the same
    /// millisecond, and the reset hid the mark. Through the shared model the mark lands after the reset.
    @Test("exact episodes marked in the reset's own millisecond land after it")
    func exactMarkLandsAfterReset() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001",
                                            now: { Date(timeIntervalSince1970: 300) })
        try await model.note(detail())
        _ = try await model.setEpisodes(id, coords: coords(1...2), watched: true, at: Date(timeIntervalSince1970: 100))
        #expect(try await model.unwatchAll(id))
        #expect(await model.seriesState(for: id)?.watchedCount == 0)

        let events = try #require(try await model.setEpisodes(id, coords: coords(1...3), watched: true))
        #expect(events.count == 3, "every episode the reset hid is a new Seen for the trackers")
        #expect(await model.seriesState(for: id)?.isComplete == true)
    }

    @Test("exact unmarks clear only the named watched episodes; repeating either changes nothing")
    func exactUnmark() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        try await model.note(detail())
        #expect(try await model.setEpisodes(id, coords: coords(1...3), watched: true, display: item())?.count == 3)
        #expect(try await model.setEpisodes(id, coords: coords(1...3), watched: true) == [])
        #expect(try await model.setEpisodes(id, coords: [EpisodeCoord(season: 1, episode: 2)], watched: false)?.count == 1)
        #expect(try await model.setEpisodes(id, coords: [EpisodeCoord(season: 1, episode: 2)], watched: false) == [])
        let watched = await model.selections(for: id).filter(\.isWatched).map(\.coord.episode)
        #expect(watched == [1, 3])
    }

    @Test("a tracker's watched bit is timeless, sticky against nothing newer, and never fills a reset series")
    func trackerBits() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        try await model.note(detail())
        _ = try await model.record(series: item(), season: 1, episode: 1, progress: 0.4, seconds: 300)
        #expect(try await model.noteWatchedFromTracker([(id, EpisodeCoord(season: 1, episode: 1)),
                                                        (id, EpisodeCoord(season: 1, episode: 2))]))
        let rows = try #require(await model.seriesRecords(for: [id])[id]).rows
        let bit = try #require(rows.first { $0.episode == 2 })
        #expect(bit.progress.at.t == 0 && bit.progress.value == 1)
        #expect(rows.first { $0.episode == 1 }?.progress.value == 0.4, "a row with its own time is never replaced")
        #expect(try await model.trackerEvents().allSatisfy { $0.after.episode?.episode != 2 },
                "a bit that came from a tracker is not sent back to one")

        #expect(try await model.unwatchAll(id))
        #expect(try await !model.noteWatchedFromTracker([(id, EpisodeCoord(season: 1, episode: 3))]))
    }

    @Test("a record with no display keeps the cached one; noteDisplay names a series alone")
    func displayIsKept() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        #expect(try await model.record(id: id, display: nil, season: 1, episode: 1, progress: 0.2))
        #expect(await model.seriesRecords(for: [id])[id]?.display == nil)
        #expect(try await model.noteDisplay(item()))
        #expect(try await model.record(id: id, display: nil, season: 1, episode: 1, progress: 0.3))
        #expect(await model.seriesRecords(for: [id])[id]?.display?.title == "The Office")
    }

    @Test("restore puts back only what the refused action still owns")
    func checkpointRestore() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        try await model.note(detail())
        _ = try await model.setEpisodes(id, coords: [EpisodeCoord(season: 1, episode: 1)], watched: true)
        let checkpoint = await model.checkpoint(id)
        _ = try await model.setEpisodes(id, coords: coords(1...3), watched: true)
        let receipt = await model.receipt(since: checkpoint)
        // A newer change to episode 3 after the refused action: it must survive the rollback.
        _ = try await model.record(series: item(), season: 1, episode: 3, progress: 0.5)
        #expect(try await model.restore(receipt))
        let progress = Dictionary(uniqueKeysWithValues: await model.selections(for: id).map {
            ($0.coord.episode, $0.progress)
        })
        #expect(progress == [1: 1, 2: 0, 3: 0.5])
        #expect(try await model.trackerEvents().filter { $0.after.episode?.episode == 2 }.isEmpty,
                "the refused action's tracker intent is withdrawn")
    }

    @Test("the record log's states follow every write without rebuilding the rest")
    func cachedStatesFollowWrites() async throws {
        let model = try EpisodeLibraryModel(path: ":memory:", deviceID: "0000000000000001")
        _ = try await model.setEpisodes(id, coords: coords(1...2), watched: true)
        #expect(await model.episodeStates().count == 2)
        _ = try await model.record(series: item(), season: 1, episode: 3, progress: 0.5)
        let states = await model.episodeStates()
        #expect(states.count == 3)
        #expect(states.first { $0.episode == 3 }?.progress == 0.5)
    }

    @Test("an import merges into held rows and running it again changes nothing")
    func importIsIdempotent() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var legacy = EpisodeLibraryModel.LegacyImport()
        legacy.rows = [EpisodeRow(schema: TitleRow.currentSchema, title: WireTitle(type: .tv, id: id.id.rawValue),
                                  season: 1, episode: 1,
                                  progress: WireProgress(value: 1, at: WireStamp(t: 5_000, c: 0, d: "old"), viewing: 0))]
        legacy.extras = [id: TitleExtras(dismissedAt: Date(timeIntervalSince1970: 9))]
        legacy.displays = [item()]
        try EpisodeLibraryModel.importLegacy(legacy, path: path)
        let first = try EpisodeLibraryModel(path: path, deviceID: "0000000000000001")
        let revision = await first.durableRevision()
        try EpisodeLibraryModel.importLegacy(legacy, path: path)
        let second = try EpisodeLibraryModel(path: path, deviceID: "0000000000000001")
        #expect(await second.durableRevision() == revision)
        let record = try #require(await second.seriesRecords(for: [id])[id])
        #expect(record.rows.count == 1 && record.dismissedAt == Date(timeIntervalSince1970: 9))
        #expect(record.display?.title == "The Office")
    }

    @Test("a main-actor store answers synchronously on the main actor, and hands its opened records over once")
    @MainActor
    func mainActorStore() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("main-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let seed = try EpisodeLibraryModel(path: path, deviceID: "0000000000000001", runsOnMainActor: true)
        let written = try seed.assumeIsolated { try $0.setEpisodes(id, coords: coords(1...1), watched: true) }
        #expect(written?.count == 1)
        let reopened = try EpisodeLibraryModel(path: path, deviceID: "0000000000000001", runsOnMainActor: true,
                                               keepsOpenedRecords: true)
        #expect(reopened.takeOpenedRecords()?[id]?.rows.count == 1)
        #expect(reopened.takeOpenedRecords() == nil)
        #expect(reopened.assumeIsolated { $0.seriesRecords(for: [id])[id]?.rows.count } == 1)
    }
}
