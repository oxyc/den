import DenKit
import Foundation
import Testing
@testable import DenLibraryClient

@MainActor
@Suite("Paused progress persistence")
struct PausedProgressPersistenceTests {
    private actor CountingLibraryStore: LibraryStore {
        private let inner = InMemoryLibraryStore()
        private(set) var upsertCount = 0

        func item(_ id: MediaIdentifier) async -> LibraryRecord? { await inner.item(id) }
        func upsert(_ item: LibraryRecord) async throws {
            upsertCount += 1
            try await inner.upsert(item)
        }
        func allActive() async -> [LibraryRecord] { await inner.allActive() }
        func allIncludingTombstones() async -> [LibraryRecord] { await inner.allIncludingTombstones() }
        func watchlist() async -> [LibraryRecord] { await inner.watchlist() }
        func continueWatching() async -> [LibraryRecord] { await inner.continueWatching() }
        func revision() async -> Int? { await inner.revision() }
        func durableRevision() async -> Int? { await inner.durableRevision() }
    }

    @Test("periodic unchanged paused movie progress does not write or restamp, while explicit pause and changes do")
    func moviePeriodicPausedNoOpAndExplicitRestamp() async throws {
        let store = CountingLibraryStore()
        let nowBox = LockedDate(Date(timeIntervalSince1970: 1_700_000_000))
        var changes = 0
        let model = LibraryModel(store: store, now: { nowBox.get() })
        model.onChange = { changes += 1 }
        let movie = MediaIdentifier(550, .movie)

        #expect(await model.updateProgress(movie, to: 0.4, timeSeconds: 960, playing: true, syncsSoon: false))
        #expect(await store.upsertCount == 1)
        #expect(changes == 0)

        nowBox.advance(by: 15)
        #expect(await model.updateProgress(movie, to: 0.4, timeSeconds: 960, playing: false, syncsSoon: true))
        let pausedAt = try #require(await model.durableRecord(movie)?.progress.at)
        #expect(await store.upsertCount == 2)
        #expect(changes == 1)

        // Periodic paused ticks at the same position are a storage-boundary no-op.
        nowBox.advance(by: 60)
        #expect(await model.updateProgress(movie, to: 0.4, timeSeconds: 960, playing: false, syncsSoon: false))
        #expect(await store.upsertCount == 2)
        #expect(changes == 1)
        #expect(await model.durableRecord(movie)?.progress.at == pausedAt)

        // Wrong viewing still fails the fencing check even on an otherwise unchanged paused tick.
        #expect(!(await model.updateProgress(
            movie, to: 0.4, timeSeconds: 960, playing: false, syncsSoon: false, expectedViewing: 9
        )))
        #expect(await store.upsertCount == 2)

        // Explicit pause/exit (`syncsSoon: true`) still restamps once.
        nowBox.advance(by: 30)
        #expect(await model.updateProgress(movie, to: 0.4, timeSeconds: 960, playing: false, syncsSoon: true))
        #expect(await store.upsertCount == 3)
        #expect(changes == 2)
        #expect(try #require(await model.durableRecord(movie)?.progress.at) > pausedAt)

        // A changed position writes once.
        nowBox.advance(by: 30)
        #expect(await model.updateProgress(movie, to: 0.5, timeSeconds: 1_200, playing: true, syncsSoon: false))
        #expect(await store.upsertCount == 4)
        #expect(await model.durableRecord(movie)?.timeSeconds == 1_200)
    }

    @Test("periodic unchanged paused episode progress does not write or bump revision, while explicit restamp does")
    func episodePeriodicPausedNoOpAndExplicitRestamp() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "den-paused-episode-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nowBox = LockedDate(Date(timeIntervalSince1970: 1_700_000_000))
        let path = root.appending(path: "episodes.sqlite").path
        let episodes = try EpisodeLibraryModel(path: path, deviceID: "dev-1", now: { nowBox.get() })
        let series = MediaItem(
            identifier: MediaIdentifier(1_396, .tv), title: "Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let coord = EpisodeCoord(season: 1, episode: 1)

        #expect(try await episodes.record(series: series, season: 1, episode: 1, progress: 0.4, seconds: 960, playing: true))
        nowBox.advance(by: 15)
        #expect(try await episodes.record(
            series: series, season: 1, episode: 1, progress: 0.4, seconds: 960, playing: false, restampsUnchanged: true
        ))
        let pausedReceipt = try #require(await episodes.playbackReceipt(for: series.identifier, coord: coord))
        let pausedRevision = await episodes.contentRevision

        // Unchanged periodic write is rejected by EpisodeRow without writing or bumping contentRevision.
        nowBox.advance(by: 60)
        #expect(!(try await episodes.record(
            series: series, season: 1, episode: 1, progress: 0.4, seconds: 960, playing: false, restampsUnchanged: false
        )))
        #expect(await episodes.contentRevision == pausedRevision)
        #expect(await episodes.playbackReceipt(for: series.identifier, coord: coord)?.updatedAt == pausedReceipt.updatedAt)

        // Explicit pause/exit restamp writes once and advances timestamp + revision.
        nowBox.advance(by: 30)
        #expect(try await episodes.record(
            series: series, season: 1, episode: 1, progress: 0.4, seconds: 960, playing: false, restampsUnchanged: true
        ))
        #expect(await episodes.contentRevision == pausedRevision + 1)
        let restamped = try #require(await episodes.playbackReceipt(for: series.identifier, coord: coord))
        #expect(restamped.updatedAt > pausedReceipt.updatedAt)
    }
}

private final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ initial: Date) { value = initial }

    func get() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}
