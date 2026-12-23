import Foundation
import Testing
@testable import DenKit

@Suite("Reco pipeline")
struct RecoTests {
    // A fake related-titles source — no HTTP.
    struct FakeSource: RelatedTitlesSource {
        var recommended: [MediaItem]
        var similarItems: [MediaItem]
        func recommendations(_ id: MediaIdentifier, page: Int) async throws -> Page<MediaItem> {
            Page(items: recommended, page: 1, totalPages: 1)
        }
        func similar(_ id: MediaIdentifier, page: Int) async throws -> Page<MediaItem> {
            Page(items: similarItems, page: 1, totalPages: 1)
        }
    }

    // A stub provider whose availability + payload are configurable.
    struct StubProvider: RecoProvider {
        let tier: RecoTier
        let available: Bool
        var payload: [MediaItem] = []
        func isAvailable() async -> Bool { available }
        func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>, limit: Int) async throws -> [MediaItem] {
            payload.filter { !excluding.contains($0.identifier) }
        }
    }

    // A tier that is switched on and then fails: a 403, in miniature.
    struct FailingProvider: RecoProvider {
        struct Failed: Error {}
        let tier: RecoTier
        func isAvailable() async -> Bool { true }
        func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>, limit: Int) async throws -> [MediaItem] {
            throw Failed()
        }
    }

    // A tier whose answers are the same list whatever title you ask about.
    struct SeedBlindProvider: RecoProvider {
        let tier: RecoTier
        var payload: [MediaItem] = []
        var servesSeeds: Bool { false }
        func isAvailable() async -> Bool { true }
        func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>, limit: Int) async throws -> [MediaItem] {
            payload
        }
    }

    private func item(_ id: Int, _ type: MediaType = .movie) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, type), title: "T\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    @Test("TMDB tier merges recommendations + similar and dedupes")
    func test_reco_mergeAndDedupe() async throws {
        let source = FakeSource(recommended: [item(1), item(2)], similarItems: [item(2), item(3)])
        let provider = TMDBRecoProvider(source: source)
        let recs = try await provider.recommendations(for: MediaIdentifier(99, .movie))
        #expect(recs.map { $0.tmdbID.rawValue } == [1, 2, 3])   // 2 deduped, recommendations first
    }

    @Test("TMDB tier excludes watched + the seed itself")
    func test_reco_excludesWatchedAndSeed() async throws {
        let source = FakeSource(recommended: [item(1), item(2), item(5)], similarItems: [item(5)])
        let provider = TMDBRecoProvider(source: source)
        let recs = try await provider.recommendations(
            for: MediaIdentifier(2, .movie),                 // seed == item 2
            excluding: [MediaIdentifier(1, .movie)])         // already watched item 1
        #expect(recs.map { $0.tmdbID.rawValue } == [5])
    }

    @Test("TMDB tier honours the limit")
    func test_reco_limit() async throws {
        let source = FakeSource(recommended: (1...10).map { item($0) }, similarItems: [])
        let provider = TMDBRecoProvider(source: source)
        let recs = try await provider.recommendations(for: MediaIdentifier(99, .movie), limit: 3)
        #expect(recs.count == 3)
    }

    @Test("a tier that fails hands the question down instead of ending it")
    func test_pipeline_fallsThroughOnFailure() async throws {
        let pipeline = RecoPipeline([
            StubProvider(tier: .tmdb, available: true, payload: [item(1)]),
            FailingProvider(tier: .ai),
        ])
        let recs = try await pipeline.recommendations(for: MediaIdentifier(9, .movie))
        #expect(recs.map { $0.tmdbID.rawValue } == [1])
    }

    @Test("a cancelled ask stops at the tier that failed rather than asking the next")
    func test_pipeline_stopsWhenCancelled() async throws {
        let pipeline = RecoPipeline([
            StubProvider(tier: .tmdb, available: true, payload: [item(1)]),
            FailingProvider(tier: .ai),
        ])
        let recs = try await Task {
            withUnsafeCurrentTask { $0?.cancel() }   // the row that asked has scrolled away
            return try await pipeline.recommendations(for: MediaIdentifier(9, .movie))
        }.value
        #expect(recs.isEmpty)
    }

    @Test("a tier with nothing to say hands the question down too")
    func test_pipeline_fallsThroughOnEmpty() async throws {
        let pipeline = RecoPipeline([
            StubProvider(tier: .tmdb, available: true, payload: [item(1)]),
            StubProvider(tier: .ai, available: true, payload: []),
        ])
        let recs = try await pipeline.recommendations(for: MediaIdentifier(9, .movie))
        #expect(recs.map { $0.tmdbID.rawValue } == [1])
    }

    @Test("a seed-blind tier is passed over for a seeded ask, but still serves the aggregate")
    func test_pipeline_skipsSeedBlindTierWhenSeeded() async throws {
        let pipeline = RecoPipeline([
            StubProvider(tier: .tmdb, available: true, payload: [item(1)]),
            SeedBlindProvider(tier: .ai, payload: [item(7)]),
        ])
        let seeded = try await pipeline.recommendations(for: MediaIdentifier(9, .movie))
        #expect(seeded.map { $0.tmdbID.rawValue } == [1], "\"Because you watched\" must come from the seed")
        let aggregate = try await pipeline.youMightAlsoLike(seeds: [MediaIdentifier(9, .movie)])
        #expect(aggregate.map { $0.tmdbID.rawValue } == [7], "the account-level list is fair game here")
    }

    @Test("pipeline serves from the highest available tier")
    func test_reco_pipelinePicksHighestAvailable() async throws {
        let tmdb = StubProvider(tier: .tmdb, available: true, payload: [item(300)])
        let ai = StubProvider(tier: .ai, available: true, payload: [item(100)])
        let pipeline = RecoPipeline([tmdb, ai])   // unsorted on purpose
        #expect(await pipeline.activeProvider()?.tier == .ai)
        #expect(try await pipeline.recommendations(for: MediaIdentifier(1, .movie)).map { $0.tmdbID.rawValue } == [100])

        let offline = RecoPipeline([tmdb, StubProvider(tier: .ai, available: false, payload: [item(100)])])
        #expect(await offline.activeProvider()?.tier == .tmdb)   // ai unavailable → tmdb serves
    }

    @Test("pipeline falls back to TMDB when higher tiers are unavailable")
    func test_reco_pipelineFallsBack() async throws {
        let ai = StubProvider(tier: .ai, available: false)
        let tmdb = StubProvider(tier: .tmdb, available: true, payload: [item(7)])
        let pipeline = RecoPipeline([ai, tmdb])
        #expect(await pipeline.activeProvider()?.tier == .tmdb)
    }

    @Test("pipeline with no available tier returns empty, not an error")
    func test_reco_pipelineNoneAvailable() async throws {
        let pipeline = RecoPipeline([StubProvider(tier: .ai, available: false)])
        let recs = try await pipeline.recommendations(for: MediaIdentifier(1, .movie))
        #expect(recs.isEmpty)
    }

    @Test("youMightAlsoLike aggregates seeds, dedupes, excludes seeds")
    func test_reco_youMightAlsoLike() async throws {
        // Provider returns, for any seed, a fixed pool minus exclusions.
        let provider = StubProvider(tier: .tmdb, available: true,
                                    payload: [item(1), item(2), item(3), item(10), item(11)])
        let pipeline = RecoPipeline([provider])
        let recs = try await pipeline.youMightAlsoLike(
            seeds: [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)], limit: 10)
        let ids = recs.map { $0.tmdbID.rawValue }
        #expect(ids.contains(10) && ids.contains(11) && ids.contains(3))
        #expect(!ids.contains(1) && !ids.contains(2))   // seeds excluded
        #expect(Set(ids).count == ids.count)             // deduped
    }
    // AUD-08 — youMightAlsoLike fans out across seeds concurrently + dedupes.
    private actor ConcurrencyTracker {
        private(set) var maxConcurrent = 0
        private var current = 0
        func enter() { current += 1; maxConcurrent = max(maxConcurrent, current) }
        func leave() { current -= 1 }
    }

    private struct PerSeedProvider: RecoProvider {
        let tier = RecoTier.tmdb
        let recs: [MediaIdentifier: [MediaItem]]
        let tracker: ConcurrencyTracker?
        func isAvailable() async -> Bool { true }
        func recommendations(for seed: MediaIdentifier, excluding: Set<MediaIdentifier>, limit: Int) async throws -> [MediaItem] {
            await tracker?.enter()
            if tracker != nil { try? await Task.sleep(for: .milliseconds(40)) }   // overlap window
            await tracker?.leave()
            return (recs[seed] ?? []).filter { !excluding.contains($0.identifier) }
        }
    }

    @Test("youMightAlsoLike fans out across seeds concurrently (AC1)")
    func test_reco_fanOutIsParallel() async throws {
        let tracker = ConcurrencyTracker()
        let seeds = [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie), MediaIdentifier(3, .movie)]
        let recs = Dictionary(uniqueKeysWithValues: seeds.enumerated().map { ($0.element, [item(100 + $0.offset)]) })
        let pipeline = RecoPipeline([PerSeedProvider(recs: recs, tracker: tracker)])
        _ = try await pipeline.youMightAlsoLike(seeds: seeds, limit: 20)
        let maxC = await tracker.maxConcurrent
        #expect(maxC > 1, "seeds were fetched concurrently (max concurrent = \(maxC))")
    }

    @Test("youMightAlsoLike dedupes across seeds + excludes seeds (AC2)")
    func test_reco_dedupesAcrossRows() async throws {
        let seeds = [MediaIdentifier(1, .movie), MediaIdentifier(2, .movie)]
        let shared = item(10)
        let recs = [seeds[0]: [shared, item(11)], seeds[1]: [shared, item(12), item(1)]]   // item 1 == a seed
        let pipeline = RecoPipeline([PerSeedProvider(recs: recs, tracker: nil)])
        let result = try await pipeline.youMightAlsoLike(seeds: seeds, limit: 20)
        let ids = result.map(\.tmdbID.rawValue)
        #expect(Set(ids).count == ids.count, "no duplicate across rows")
        #expect(!ids.contains(1), "seeds excluded")
        #expect(Set(ids) == [10, 11, 12], "got \(ids)")
    }
}
