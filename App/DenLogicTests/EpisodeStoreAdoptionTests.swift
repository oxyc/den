import DenKit
import DenLibraryClient
import Foundation
import Testing
@testable import Den

/// The tvOS episode store is the shared one (`EpisodeLibraryModel`, the iPhone's): its screens read and write
/// through it, a bulk mark after a reset lands past the reset as on the iPhone, both apps reach the same rows for the
/// same actions, and the store tvOS kept before is moved over once.
@MainActor
@Suite("tvOS adopts the shared episode store")
struct EpisodeStoreAdoptionTests {
    private let id = MediaIdentifier(1_393, .tv)

    /// Read and moved on the main actor only, by both stores under test.
    private final class Clock: @unchecked Sendable {
        var t: Date
        init(_ t: Date) { self.t = t }
    }

    private func source(_ id: String, group: String) -> RankedStream {
        let hints = BehaviorHints(bingeGroup: group, notWebReady: false, proxyHeaders: nil,
                                  countryAllowlist: nil, videoHash: nil, videoSize: nil)
        return RankedStream(stream: AddonStream(id: id, url: URL(string: "https://x/\(id)")!, title: id,
                                                behaviorHints: hints),
                            metadata: StreamMetadata())
    }

    private func item() -> MediaItem {
        MediaItem(identifier: id, title: "The Office", overview: "", posterPath: "/o.jpg", backdropPath: nil,
                  voteAverage: 8.6, releaseDate: nil)
    }

    private func detail() -> MediaDetail {
        MediaDetail(identifier: id, title: "The Office", overview: "", tagline: nil, posterPath: "/o.jpg",
                    backdropPath: nil, voteAverage: 8.6, releaseDate: nil, genres: [], runtime: 24,
                    status: "Ended", homepage: nil,
                    seasons: [Season(id: TMDBID(11), seasonNumber: 1, name: "Season 1", overview: "",
                                     posterPath: nil, episodeCount: 3, airDate: nil)],
                    originalLanguage: "en", lastEpisodeToAir: EpisodeCoord(season: 1, episode: 3))
    }

    private func defaults() throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: "den.test.\(UUID().uuidString)"))
        defaults.set("aaaaaaaaaaaaaaaa", forKey: LibraryDeviceIdentity.defaultsKey)
        return defaults
    }

    private func temporaryPath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("episodes-\(UUID().uuidString).sqlite").path
    }

    @Test("what the TV writes is the shared store's rows, read back by the iPhone's model at the same path")
    func writesLandInTheSharedStore() throws {
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = EpisodeProgressStore(path: path, defaults: try defaults())
        store.noteShape(detail())
        #expect(store.markEpisodes(series: id, coords: [(1, 1), (1, 2)], watched: true, seriesItem: item()))
        #expect(store.record(series: id, season: 1, episode: 3, fraction: 0.4, seriesItem: item(), timeSeconds: 600))
        store.dismiss(id)

        let shared = try EpisodeLibraryModel(path: path, deviceID: "bbbbbbbbbbbbbbbb", runsOnMainActor: true)
        let record = try #require(shared.assumeIsolated { $0.seriesRecords(for: [id])[id] })
        #expect(record.rows.count == 3)
        #expect(record.dismissedAt != nil)
        #expect(record.display?.title == "The Office")
        let state = try #require(shared.assumeIsolated { $0.seriesState(for: id) })
        #expect(state.watchedCount == 2 && state.nextUp == EpisodeCoord(season: 1, episode: 3))
        let receipt = try #require(shared.assumeIsolated { $0.playbackReceipt(for: id, coord: EpisodeCoord(season: 1, episode: 3)) })
        #expect(receipt.seconds == 600)
    }

    @Test("a row another device sent shows on the TV's screens once merged")
    func mergedRowsShow() throws {
        let store = EpisodeProgressStore(defaults: try defaults())
        let row = EpisodeRow(schema: TitleRow.currentSchema, title: WireTitle(type: .tv, id: id.id.rawValue),
                             season: 2, episode: 5,
                             progress: WireProgress(value: 0.3, at: WireStamp(t: 1_800_000_000_000, c: 0, d: "phone"),
                                                    viewing: 0, seconds: 420))
        #expect(store.mergeFromLog(episodes: [try #require(EpisodeState(row: row))], extras: [:]))
        #expect(store.fraction(series: id, season: 2, episode: 5) == 0.3)
        #expect(store.resumeSeconds(series: id, season: 2, episode: 5) == 420)
        #expect(store.isStarted(series: id))
        #expect(!store.mergeFromLog(episodes: [try #require(EpisodeState(row: row))], extras: [:]), "a repeat is no change")
    }

    /// The defect the TV had of its own: a bulk mark stamped at `asOf ?? now()` tied a reset made in the same
    /// millisecond, and the reset hid it — Seen right after Unwatch all marked nothing.
    @Test("Seen right after Unwatch all, in the same millisecond, lands after the reset")
    func bulkMarkAfterResetInTheSameMillisecond() throws {
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let store = EpisodeProgressStore(defaults: try defaults(), now: { clock.t })
        store.noteShape(detail())
        #expect(store.markEpisodes(series: id, coords: [(1, 1), (1, 2), (1, 3)], watched: true, seriesItem: item()))
        clock.t = clock.t.addingTimeInterval(60)
        #expect(store.clear(series: id))
        #expect(!store.isWatched(series: id, season: 1, episode: 1))

        // The same clock reading as the reset.
        #expect(store.markEpisodes(series: id, coords: [(1, 1), (1, 2), (1, 3)], watched: true))
        for episode in 1...3 {
            #expect(store.isWatched(series: id, season: 1, episode: episode), "S1E\(episode) is past the reset")
        }
        let state = store.seriesProgress(id, seasons: detail().seasons, lastAired: detail().lastEpisodeToAir).state
        #expect(state.isComplete)
    }

    /// One household's actions on the TV and on the iPhone's model: both reach the same episode states, and the TV's
    /// screens read what the iPhone's selections say.
    @Test("the TV and the iPhone reach the same rows for the same actions")
    func parityWithTheIPhoneModel() throws {
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let tv = EpisodeProgressStore(defaults: try defaults(), now: { clock.t })
        let phone = try EpisodeLibraryModel(path: ":memory:", deviceID: "aaaaaaaaaaaaaaaa", runsOnMainActor: true,
                                            now: { clock.t })
        let (detail, item) = (detail(), item())
        tv.noteShape(detail)
        _ = try phone.assumeIsolated { try $0.note(detail) }

        // Seen on two episodes, part of the third played, then the season reset, then the first seen again.
        let id = self.id
        #expect(tv.markEpisodes(series: id, coords: [(1, 1), (1, 2)], watched: true, seriesItem: item))
        _ = try phone.assumeIsolated {
            try $0.setEpisodes(id, coords: [EpisodeCoord(season: 1, episode: 1), EpisodeCoord(season: 1, episode: 2)],
                               watched: true, display: item)
        }
        clock.t = clock.t.addingTimeInterval(60)
        #expect(tv.record(series: id, season: 1, episode: 3, fraction: 0.5, timeSeconds: 700))
        _ = try phone.assumeIsolated {
            try $0.record(series: item, season: 1, episode: 3, progress: 0.5, seconds: 700)
        }
        #expect(tv.clear(series: id))
        _ = try phone.assumeIsolated { try $0.unwatchAll(id) }
        #expect(tv.markEpisode(series: id, season: 1, episode: 1, watched: true))
        _ = try phone.assumeIsolated { try $0.setEpisodes(id, coords: [EpisodeCoord(season: 1, episode: 1)], watched: true) }

        func wire(_ states: [EpisodeState]) -> [String] {
            states.map { "\($0.season):\($0.episode) \($0.progress ?? -1) \($0.progressAt?.timeIntervalSince1970 ?? -1) "
                + "\($0.seconds ?? -1) \($0.unwatchedAt?.timeIntervalSince1970 ?? -1)" }.sorted()
        }
        let tvStates = tv.model.assumeIsolated { model in model.seriesRecords(for: [id])[id]?.rows ?? [] }
            .compactMap(EpisodeState.init(row:))
        let phoneStates = phone.assumeIsolated { model in model.seriesRecords(for: [id])[id]?.rows ?? [] }
            .compactMap(EpisodeState.init(row:))
        #expect(!tvStates.isEmpty && wire(tvStates) == wire(phoneStates))
        let tvRecord = tv.model.assumeIsolated { $0.seriesRecords(for: [id])[id] }
        let phoneRecord = phone.assumeIsolated { $0.seriesRecords(for: [id])[id] }
        #expect(tvRecord?.episodesResetAt == phoneRecord?.episodesResetAt && tvRecord?.episodesResetAt != nil)
        for selection in phone.assumeIsolated({ $0.selections(for: id) }) {
            let coord = selection.coord
            #expect(tv.isWatched(series: id, season: coord.season, episode: coord.episode) == selection.isWatched,
                    "S\(coord.season)E\(coord.episode)")
            #expect(tv.fraction(series: id, season: coord.season, episode: coord.episode) == selection.progress)
        }
    }

    /// The store tvOS kept before — its `episode_marks` table and a UserDefaults blob — moves over once: progress,
    /// flags, a reset, a dismissal, the layout, names, the still and release, the pack choice and the pending
    /// tracker intent; the old rows are gone, and opening again changes nothing.
    @Test("the earlier tvOS store is moved over once, and nothing of it is lost")
    // swiftlint:disable:next function_body_length
    func earlierStoreIsMovedOver() throws {
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let defaults = try defaults()
        let other = MediaIdentifier(77, .tv)
        let encoder = JSONEncoder()
        let old = try KeyValueTable(path: path, table: EpisodeLegacyStore.tableName)
        let mark = EpisodeProgressStore.Mark(
            type: "tv", id: id.id.rawValue, season: 1, episode: 3, fraction: 0.4,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100), title: "The Office", posterPath: "/o.jpg",
            voteAverage: 8.6, stillPath: "/s3.jpg", timeSeconds: 600, chosenStreamID: "release-3")
        let seen = EpisodeRow(schema: TitleRow.currentSchema, title: WireTitle(type: .tv, id: id.id.rawValue),
                              season: 1, episode: 1,
                              progress: WireProgress(value: 1, at: WireStamp(t: 1_700_000_000_000, c: 0, d: "tv"), viewing: 0))
        let shape = EpisodeProgressStore.SeriesShape(
            episodeCounts: [1: 3], lastAiredSeason: 1, lastAiredEpisode: 3, backdropPath: "/b.jpg",
            notedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let event = try #require(try TrackerEvent.capture(
            before: .episode(EpisodeRow(schema: TitleRow.currentSchema, title: WireTitle(type: .tv, id: id.id.rawValue),
                                        season: 1, episode: 1, progress: WireProgress(value: 0, at: .zero, viewing: 0))),
            after: .episode(seen), at: seen.progress.at))
        try old.apply(put: [
            ("tv:1393:1:3", try encoder.encode(mark)),
            ("canonical:tv:1393:1:1", try encoder.encode(seen)),
            ("state:watched:tv:1393:1:2", try encoder.encode(true)),
            ("state:shape:tv:1393", try encoder.encode(shape)),
            ("state:dismissed:tv:1393", try encoder.encode(Date(timeIntervalSince1970: 1_700_000_050))),
            ("state:affinity:tv:1393", try encoder.encode(EpisodeProgressStore.SourceAffinity(
                bingeGroup: "PACK-A", resolutionRawValue: Resolution.fullHD1080.rawValue))),
            ("state:unwatched:tv:77", try encoder.encode(Date(timeIntervalSince1970: 1_700_000_200))),
            ("tracker-event:\(event.id)", try encoder.encode(event)),
            ("unprojected", Data()),
        ])
        // A store older than the table kept another series' marks in UserDefaults.
        let blobMark = EpisodeProgressStore.Mark(type: "tv", id: 78, season: 1, episode: 1, fraction: 1,
                                                 updatedAt: Date(timeIntervalSince1970: 1_700_000_300), title: "Blob")
        defaults.set(try encoder.encode(["tv:78:1:1": blobMark]), forKey: "den.episodeProgress.v3")

        let store = EpisodeProgressStore(path: path, defaults: defaults)
        #expect(store.isWatched(series: id, season: 1, episode: 1))
        #expect(store.isWatched(series: id, season: 1, episode: 2), "the bare flag")
        #expect(store.fraction(series: id, season: 1, episode: 3) == 0.4)
        #expect(store.resumeSeconds(series: id, season: 1, episode: 3) == 600)
        #expect(store.chosenStream(series: id, season: 1, episode: 3) == "release-3")
        #expect(store.marks["tv:1393:1:3"]?.stillPath == "/s3.jpg")
        #expect(store.marks["tv:1393:1:3"]?.title == "The Office")
        #expect(store.shapes["tv:1393"]?.episodeCounts == [1: 3])
        #expect(store.shapes["tv:1393"]?.notedAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(store.isDismissed(id, lastActivity: Date(timeIntervalSince1970: 1_700_000_000)))
        #expect(store.unwatched["tv:77"] == Date(timeIntervalSince1970: 1_700_000_200))
        #expect(store.isWatched(series: MediaIdentifier(78, .tv), season: 1, episode: 1))
        #expect(store.trackerJournal[event.id] != nil, "the pending tracker intent is still delivered")
        let candidates = [source("ranked-first", group: "PACK-B"), source("same-pack", group: "PACK-A")]
        #expect(store.prioritizingSourceAffinity(candidates, series: id, episodeStreamID: nil).first?.id == "same-pack")
        #expect(!store.isWatched(series: other, season: 1, episode: 1))

        #expect(try old.readAll().isEmpty, "the earlier rows are removed once moved")
        #expect(defaults.data(forKey: "den.episodeProgress.v3") == nil)
        let reopened = EpisodeProgressStore(path: path, defaults: defaults)
        #expect(reopened.marks == store.marks && reopened.watchedKeys == store.watchedKeys
                && reopened.canonicalEpisodes == store.canonicalEpisodes, "a second open moves nothing more")
    }
}
