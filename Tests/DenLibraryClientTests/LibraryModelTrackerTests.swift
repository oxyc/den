@testable import DenKit
import Foundation
import Testing
@testable import DenLibraryClient

@MainActor
@Suite("Library model tracker journal")
struct LibraryModelTrackerTests {
    private actor CountingStore: LibraryStore {
        private let backing = InMemoryLibraryStore()
        private(set) var activeReads = 0

        func item(_ id: MediaIdentifier) async -> LibraryRecord? { await backing.item(id) }
        func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
        func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
            try await backing.commit(item, events: events)
        }
        func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
        func allActive() async -> [LibraryRecord] {
            activeReads += 1
            return await backing.allActive()
        }
        func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
        func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
        func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
        /// No revision, so every refresh lists the library and `activeReads` counts each one.
        func revision() async -> Int? { nil }
        func durableRevision() async -> Int? { nil }
    }

    private func movie(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "M\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    @Test("a local journal event uses the injected installation id")
    func injectedIdentity() async throws {
        let store = InMemoryLibraryStore()
        let device = "0011223344556677"
        var resolutions = 0
        let model = LibraryModel(store: store, deviceIdentity: {
            resolutions += 1
            return LibraryDeviceIdentityResolution(id: device)
        })

        await model.react(movie(42), .love)

        let event = try #require(try await store.trackerEvents().first)
        #expect(resolutions == 1)
        #expect(event.at.d == device)
        #expect(event.after.title?.reaction.at.d == device)
    }

    @Test("concurrent identical desired states produce one durable tracker event")
    func concurrentDesiredStateIsIdempotent() async throws {
        let store = InMemoryLibraryStore()
        let item = movie(43)
        try await store.upsert(LibraryRecord(
            id: item.identifier, status: .watched, addedAt: Date(timeIntervalSince1970: 1),
            title: item.title, at: Date(timeIntervalSince1970: 1)
        ))
        let model = LibraryModel(store: store)

        async let first = model.setWatchlist(item, listed: true)
        async let second = model.setWatchlist(item, listed: true)

        #expect(await first)
        #expect(await second)
        #expect(try await store.trackerEvents().count == 1)
    }

    @Test("an explicit same-state action still records a newer tracker event")
    func sameStateActionReassertsIntent() async throws {
        let store = InMemoryLibraryStore()
        let item = movie(44)
        try await store.upsert(LibraryStateMachine.markWatched(
            LibraryRecord(id: item.identifier, addedAt: Date(timeIntervalSince1970: 1),
                          title: item.title, at: Date(timeIntervalSince1970: 1)),
            at: Date(timeIntervalSince1970: 2)
        ))
        let model = LibraryModel(store: store)

        #expect(await model.markWatched(item.identifier, at: Date(timeIntervalSince1970: 3)))
        #expect(await model.markWatched(item.identifier, at: Date(timeIntervalSince1970: 4)))
        #expect(try await store.trackerEvents().count == 2)
    }

    @Test("one refresh reads the active library once for all projections")
    func refreshReadsOnce() async {
        let store = CountingStore()
        let model = LibraryModel(store: store)

        await model.refresh()

        #expect(await store.activeReads == 1)
    }

    @Test("receipt progress cannot replace a newer local edit")
    func receiptPreservesNewerProgress() async throws {
        let store = InMemoryLibraryStore()
        let id = MediaIdentifier(550, .movie)
        let newer = Date(timeIntervalSince1970: 2_000)
        let older = Date(timeIntervalSince1970: 1_000)
        try await store.upsert(
            LibraryRecord(id: id, status: .inProgress, progress: 0.8, timeSeconds: 4_000,
                          addedAt: newer, title: "Fight Club", at: newer)
        )
        let model = LibraryModel(store: store)
        await model.refresh()

        #expect(await model.updateProgress(id, to: 0.2, timeSeconds: 1_000, at: older,
                                           preservingNewer: true))
        let held = try #require(await store.item(id))
        #expect(held.progress.value == 0.8)
        #expect(held.timeSeconds == 4_000)
    }

    @Test("paired movie receipts reactivate a tombstone, while an older receipt cannot")
    func pairedReceiptReactivatesOnlyWhenNewer() async throws {
        let store = InMemoryLibraryStore()
        let id = MediaIdentifier(550, .movie)
        let removedAt = Date(timeIntervalSince1970: 2_000)
        var removed = LibraryRecord(id: id, status: .inProgress, progress: 0.4,
                                    timeSeconds: 2_400, addedAt: removedAt,
                                    title: "Fight Club", at: Date(timeIntervalSince1970: 1_000))
        removed.isDeleted = Stamped(true, at: removedAt)
        try await store.upsert(removed)
        let model = LibraryModel(store: store)
        await model.refresh()
        let episodes = try EpisodeLibraryModel(path: ":memory:", deviceID: "0123456789abcdef")
        let effects = PairedPlaybackReceiptEffects(library: model, episodes: episodes)

        #expect(await effects.apply(PlaybackReceiptEffect(
            title: id, season: nil, episode: nil, progress: 0.3, seconds: 1_800,
            endedAt: Date(timeIntervalSince1970: 1_500)
        )))
        #expect(await store.item(id)?.isDeleted.value == true)
        #expect(model.continueWatching.isEmpty)

        #expect(await effects.apply(PlaybackReceiptEffect(
            title: id, season: nil, episode: nil, progress: 0.5, seconds: 3_000,
            endedAt: Date(timeIntervalSince1970: 3_000)
        )))
        let replayed = try #require(await store.item(id))
        #expect(!replayed.isDeleted.value)
        #expect(replayed.progress.value == 0.5)
        #expect(replayed.timeSeconds == 3_000)
        #expect(model.continueWatching.map(\.id) == [id])
    }

    @Test("local playback advances past an observed future tombstone, but explicit stale receipts do not")
    func localPlaybackIssuesMonotonicReactivationStamp() async throws {
        let id = MediaIdentifier(551, .movie)
        let removedAt = Date(timeIntervalSince1970: 2_001)
        func removed() -> LibraryRecord {
            var record = LibraryRecord(id: id, status: .watched, progress: 1, timeSeconds: 3_600,
                                       addedAt: removedAt, title: "Arrival",
                                       at: Date(timeIntervalSince1970: 2_000))
            record.isDeleted = Stamped(true, at: removedAt)
            return record
        }

        let localStore = InMemoryLibraryStore()
        try await localStore.upsert(removed())
        let local = LibraryModel(store: localStore, now: { Date(timeIntervalSince1970: 2_000) })
        await local.refresh()
        #expect(await local.updateProgress(id, to: 0.4, timeSeconds: 1_440, playing: false))
        let reactivated = try #require(await localStore.item(id))
        #expect(!reactivated.isDeleted.value)
        #expect(reactivated.isDeleted.at > removedAt)
        #expect(local.continueWatching.map(\.id) == [id])

        let staleStore = InMemoryLibraryStore()
        try await staleStore.upsert(removed())
        let stale = LibraryModel(store: staleStore, now: { Date(timeIntervalSince1970: 4_000) })
        await stale.refresh()
        #expect(await stale.updateProgress(id, to: 0.4, timeSeconds: 1_440, playing: false,
                                           at: Date(timeIntervalSince1970: 1_999)))
        #expect(await staleStore.item(id)?.isDeleted.value == true)
        #expect(stale.continueWatching.isEmpty)
    }
}
