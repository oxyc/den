@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

/// Watched history and Continue Watching at the size of a real household: 500 series, 8,000 episode rows.
///
/// Each read used to scan every row once per series; history and Continue Watching now read one series' rows
/// through an index and re-read only the series a change touched. Timings are printed (`BENCH`), not asserted;
/// what is asserted is that the incremental answer is the one a freshly opened model gives.
@Suite("Episode library projection at household size")
struct EpisodeLibraryModelBenchmarkTests {
    private static let seriesCount = 500
    private static let episodesPerSeason = 8
    private let device = "0000000000000001"

    private func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .tv), title: "S\(id)", overview: "", posterPath: "/p\(id).jpg",
                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    private func detail(_ id: Int) -> MediaDetail {
        let seasons = (1...2).map {
            Season(id: TMDBID($0), seasonNumber: $0, name: "Season \($0)", overview: "", posterPath: nil,
                   episodeCount: Self.episodesPerSeason, airDate: nil)
        }
        return MediaDetail(identifier: MediaIdentifier(id, .tv), title: "S\(id)", overview: "", tagline: nil,
                           posterPath: "/p\(id).jpg", backdropPath: nil, voteAverage: 7, releaseDate: nil,
                           genres: [], runtime: 40, status: "Ended", homepage: nil, seasons: seasons,
                           originalLanguage: "en",
                           lastEpisodeToAir: EpisodeCoord(season: 2, episode: Self.episodesPerSeason))
    }

    /// Every series has seen 15 of its 16 episodes and is part-way into the last: 8,000 rows in all.
    private func household(path: String) async throws -> EpisodeLibraryModel {
        let model = try EpisodeLibraryModel(path: path, deviceID: device)
        var states: [EpisodeState] = []
        for id in 1...Self.seriesCount {
            try await model.note(detail(id))
            for season in 1...2 {
                for episode in 1...Self.episodesPerSeason {
                    let last = season == 2 && episode == Self.episodesPerSeason
                    let stamp = WireStamp(t: Int64(1_740_000_000_000 + id * 1_000 + season * 100 + episode), c: 0,
                                          d: "peer")
                    let row = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: id), season: season,
                                         episode: episode, progress: WireProgress(value: last ? 0.4 : 1, at: stamp,
                                                                                  viewing: 0))
                    states.append(try #require(EpisodeState(row: row)))
                }
            }
        }
        #expect(await model.merge(episodes: states, extras: [:]))
        return model
    }

    @Test("history and Continue Watching at 500 series and 8,000 rows, and after one progress save")
    func householdBenchmark() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("den-bench-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let model = try await household(path: url.path)

        // Cold: the first read of a freshly opened model, the fastest of nine, as other work on the machine only ever
        // adds time.
        var colds: [Duration] = []
        for _ in 0..<9 {
            let opened = try EpisodeLibraryModel(path: url.path, deviceID: device)
            let started = ContinuousClock.now
            _ = await opened.history(library: [])
            colds.append(started.duration(to: .now))
        }
        let historyCold = colds.min() ?? .zero
        let coldTally = SyncCoreTally()
        let opened = try EpisodeLibraryModel(path: url.path, deviceID: device)
        _ = await SyncCoreTally.$current.withValue(coldTally) { await opened.history(library: []) }
        let continueTally = SyncCoreTally()
        var history = await model.history(library: [])
        var start = ContinuousClock.now
        var next = await SyncCoreTally.$current.withValue(continueTally) { await model.continueWatching(library: []) }
        let continueCold = start.duration(to: .now)
        print("BENCH den-core: history cold \(coldTally.total) calls, boundary \(Self.ms(coldTally.cost.total)) ms "
              + "\(coldTally.byOp); Continue Watching cold \(continueTally.total) calls, boundary "
              + "\(Self.ms(continueTally.cost.total)) ms \(continueTally.byOp)")
        #expect(history.count == Self.seriesCount)
        #expect(history.first?.watchedEpisodes == 15 && history.first?.totalEpisodes == 16)
        #expect(next.count == Self.seriesCount)

        // One periodic save while an episode plays.
        _ = try await model.record(series: item(7), season: 2, episode: Self.episodesPerSeason, progress: 0.6,
                                   seconds: 1_500, at: Date(timeIntervalSince1970: 1_800_000_000))
        start = .now
        history = await model.history(library: [])
        let historySave = start.duration(to: .now)
        start = .now
        next = await model.continueWatching(library: [])
        let continueSave = start.duration(to: .now)
        #expect(next.first?.id == MediaIdentifier(7, .tv), "the series just played leads the row")

        // The incremental answer is the one a model opened from scratch gives.
        let reopened = try EpisodeLibraryModel(path: url.path, deviceID: device)
        #expect(await reopened.history(library: []) == history)
        #expect(await reopened.continueWatching(library: []).map(\.id) == next.map(\.id))

        print("BENCH iOS episode model (500 series, 8,000 rows): history \(Self.ms(historyCold)) ms cold, "
              + "\(Self.ms(historySave)) ms after one save; Continue Watching \(Self.ms(continueCold)) ms cold, "
              + "\(Self.ms(continueSave)) ms after one save")
    }

    /// A merge that changes one row must cost that row, not the store: folding a peer's progress save into a big
    /// library once copied every row first. What the large store adds to one merge is held against what copying its
    /// rows costs on this machine right now, so a loaded or instrumented run moves both alike. The fastest of many
    /// runs is taken throughout, as other work on the machine only ever adds time.
    @Test("merging one changed row does not copy the store")
    func mergeCostDoesNotGrowWithTheStore() async throws {
        func rows(_ count: Int) -> [EpisodeRow] {
            (0..<count).map { index in
                EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 1 + index / 100), season: 1,
                           episode: 1 + index % 100,
                           progress: WireProgress(value: 1, at: WireStamp(t: 1_000, c: 0, d: "peer"), viewing: 0))
            }
        }
        func fastestMerge(rows count: Int) async throws -> Duration {
            let model = try EpisodeLibraryModel(path: ":memory:", deviceID: device)
            let states = try rows(count).map { try #require(EpisodeState(row: $0)) }
            #expect(await model.merge(episodes: states, extras: [:]))
            var fastest = Duration.seconds(60)
            for save in 1...40 {
                let row = EpisodeRow(schema: 2, title: WireTitle(type: .tv, id: 1), season: 2, episode: 1,
                                     progress: WireProgress(value: Double(save) / 100,
                                                            at: WireStamp(t: Int64(2_000 + save), c: 0, d: "peer"),
                                                            viewing: 0))
                let state = try #require(EpisodeState(row: row))
                let started = ContinuousClock.now
                #expect(await model.merge(episodes: [state], extras: [:]))
                fastest = min(fastest, started.duration(to: .now))
            }
            return fastest
        }
        // The work the old merge did first: a copy of every row, made real by changing one.
        func fastestCopy(rows count: Int) -> Duration {
            let held = Dictionary(uniqueKeysWithValues: rows(count).map { ("row:tv:\($0.title.id):1:\($0.episode)", $0) })
            let changed = rows(1)[0]
            var fastest = Duration.seconds(60)
            for _ in 1...40 {
                let started = ContinuousClock.now
                var candidate = held
                candidate["row:tv:1:2:1"] = changed
                fastest = min(fastest, started.duration(to: .now))
                #expect(candidate.count == held.count + 1)
            }
            return fastest
        }
        let small = try await fastestMerge(rows: 500)
        let large = try await fastestMerge(rows: 50_000)
        let copy = fastestCopy(rows: 50_000)
        print("BENCH iOS episode merge of one row: \(Self.ms(small)) ms at 500 rows, \(Self.ms(large)) ms at 50,000; "
              + "copying 50,000 rows \(Self.ms(copy)) ms")
        #expect(large - small < copy / 2,
                "the large store added \(Self.ms(large - small)) ms to one merge; copying its rows costs \(Self.ms(copy)) ms")
    }

    private static func ms(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.2f", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
    }
}
