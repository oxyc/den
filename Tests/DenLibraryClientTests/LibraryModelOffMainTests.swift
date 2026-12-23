import DenKit
import Foundation
import Testing
@testable import DenLibraryClient

/// The library's collections are built off the main actor and assigned there; a refresh with nothing written does
/// no work; a film's progress save republishes from that one record. All of it must give exactly what the old
/// synchronous build gave, at the size of a real household library.
@MainActor
@Suite("Library model off the main actor")
struct LibraryModelOffMainTests {
    private nonisolated static let base = 1_750_000_000.0

    private nonisolated static func date(_ offset: Int) -> Date { Date(timeIntervalSince1970: base + Double(offset)) }

    /// Forwards to a real store, counting the reads that listed the whole library.
    private actor CountingStore: LibraryStore {
        let backing: any LibraryStore
        private(set) var fullReads = 0
        init(_ backing: any LibraryStore) { self.backing = backing }

        func item(_ id: MediaIdentifier) async -> LibraryRecord? { await backing.item(id) }
        func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
        func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
            try await backing.commit(item, events: events)
        }
        func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
        func allActive() async -> [LibraryRecord] {
            fullReads += 1
            return await backing.allActive()
        }
        func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
            let read = await backing.activeRecords(unlessAt: revision)
            if read.records != nil { fullReads += 1 }
            return read
        }
        func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
        func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
        func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
        func upsertAll(_ items: [LibraryRecord]) async throws -> Int { try await backing.upsertAll(items) }
        func revision() async -> Int? { await backing.revision() }
        func durableRevision() async -> Int? { await backing.durableRevision() }
    }

    private static func record(_ id: MediaIdentifier, _ status: WatchStatus, at offset: Int, progress: Double = 0,
                               poster: Bool = true, watchedAt: Int? = nil, deleted: Bool = false) -> LibraryRecord {
        LibraryRecord(id: id, status: status, progress: progress, timeSeconds: progress > 0 ? 1_200 : nil,
                      isDeleted: deleted, addedAt: date(offset),
                      watchedAt: status == .watched ? date(watchedAt ?? offset) : nil,
                      title: "T\(id.id.rawValue)", posterPath: poster ? "/t\(id.id.rawValue).jpg" : nil,
                      voteAverage: 7, at: date(offset))
    }

    /// 1,300 records: 140 on the watchlist (some without a poster), 60 in progress, 500 watched films and 100
    /// watched series (pairs sharing a watch date, an undated one, a replay re-stamped after its first watch), 470
    /// with only a reaction, and 30 removed.
    static func household() -> [LibraryRecord] {
        var records: [LibraryRecord] = []
        records += (1..<101).map { record(MediaIdentifier($0, .movie), .watchlist, at: 90_000 + $0, poster: $0 % 17 != 0) }
        records += (1..<41).map { record(MediaIdentifier($0, .tv), .watchlist, at: 91_000 + $0) }
        records += (200..<260).map { record(MediaIdentifier($0, .movie), .inProgress, at: 30_000 + $0 * 7, progress: 0.3) }
        records += (1_000..<1_500).map { record(MediaIdentifier($0, .movie), .watched, at: 40_000 + $0, watchedAt: 40_000 + $0 / 2) }
        records += (100..<200).map { record(MediaIdentifier($0, .tv), .watched, at: 50_000 + $0, watchedAt: 60_000 + $0 / 2) }
        records[records.count - 1].watchedAt = Date(timeIntervalSince1970: 0)
        records[records.count - 2].status = Stamped(.watched, at: date(99_000))
        records += (2_000..<2_470).map {
            var reacted = record(MediaIdentifier($0, .movie), .none, at: 20_000 + $0)
            reacted.reaction = Stamped(.like, at: date(20_000 + $0))
            return reacted
        }
        records += (3_000..<3_030).map { record(MediaIdentifier($0, .movie), .watchlist, at: 10_000 + $0, deleted: true) }
        return records
    }

    /// The collections as `LibraryModel.publish` built them before, on the main thread.
    struct Legacy: Equatable {
        let byID: [MediaIdentifier: LibraryRecord]
        let watchlist: [LibraryRecord]
        let continueWatching: [LibraryRecord]
        let watched: [LibraryRecord]

        init(_ active: [LibraryRecord], allowed: Set<MediaIdentifier>? = nil) {
            byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
            let shown = active.map { record -> LibraryRecord in
                guard let allowed, !allowed.contains(record.id) else { return record }
                var redacted = record
                redacted.title = "\(record.id.mediaType == .tv ? "TV" : "Movie") #\(record.id.id.rawValue)"
                redacted.posterPath = nil
                redacted.year = nil
                redacted.genreIDs = []
                redacted.voteAverage = nil
                return redacted
            }
            watchlist = shown.filter { $0.status.value == .watchlist && $0.posterPath != nil }
            continueWatching = shown.filter { $0.status.value == .inProgress }.sorted { $0.progress.at > $1.progress.at }
            watched = shown.filter { $0.status.value == .watched && $0.posterPath != nil }
                .sorted {
                    (LibraryCollectionPresentation.effectiveWatchDate(of: $0) ?? .distantPast)
                        > (LibraryCollectionPresentation.effectiveWatchDate(of: $1) ?? .distantPast)
                }
        }

        @MainActor
        init(_ model: LibraryModel) {
            byID = model.recordsByID
            watchlist = model.watchlist
            continueWatching = model.continueWatching
            watched = model.watched
        }
    }

    private static func sqliteStore(_ records: [LibraryRecord]) async throws -> (SQLiteLibraryStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("library-\(UUID().uuidString).sqlite")
        let store = try SQLiteLibraryStore(path: url.path)
        _ = try await store.upsertAll(records)
        return (store, url)
    }

    @Test("the off-main collections are the old synchronous build's, through each kind of change")
    func matchesTheSynchronousBuild() async throws {
        let (sqlite, url) = try await Self.sqliteStore(Self.household())
        defer { try? FileManager.default.removeItem(at: url) }
        for backing in [InMemoryLibraryStore(Self.household()) as any LibraryStore, sqlite] {
            let model = LibraryModel(store: backing, now: { Self.date(200_000) })
            await model.refresh()
            #expect(Legacy(model) == Legacy(await backing.allActive()), "first refresh")
            #expect(model.watched.count == 600 && model.watchlist.count == 135 && model.continueWatching.count == 60)

            await model.updateProgress(MediaIdentifier(210, .movie), to: 0.6, timeSeconds: 2_000, syncsSoon: false)
            #expect(Legacy(model) == Legacy(await backing.allActive()), "a progress save")
            #expect(model.continueWatching.first?.id == MediaIdentifier(210, .movie))
            await model.updateProgress(MediaIdentifier(220, .movie), to: 0.97, timeSeconds: 5_000)
            #expect(Legacy(model) == Legacy(await backing.allActive()), "a film played to the end")
            await model.updateProgress(MediaIdentifier(4_000, .movie), to: 0.1)
            #expect(Legacy(model) == Legacy(await backing.allActive()), "a first save of a title not in the library")
            await model.markWatched(MediaIdentifier(5, .movie))
            await model.remove(MediaIdentifier(1_200, .movie))
            await model.toggleWatched(MediaIdentifier(1_300, .movie).placeholder)
            #expect(Legacy(model) == Legacy(await backing.allActive()), "marked, removed and unwatched")

            let allowed = Set(Self.household().map(\.id).filter { $0.id.rawValue % 3 == 0 })
            let resolver = PairedTitleMetadataResolver()
            _ = resolver.activateKid(identity: "kid", policy: .init(maximumAge: 9, unknownRatings: .block),
                                     approved: allowed)
            model.authorizePresentation(try #require(resolver.presentationAuthorization()))
            #expect(Legacy(model) == Legacy(await backing.allActive(), allowed: allowed), "a restricted scope")
            await model.updateProgress(MediaIdentifier(230, .movie), to: 0.5)
            #expect(Legacy(model) == Legacy(await backing.allActive(), allowed: allowed), "a save in a restricted scope")
        }
    }

    @Test("a refresh with nothing written reads no record and builds nothing")
    func unchangedRefreshIsFree() async throws {
        let (sqlite, url) = try await Self.sqliteStore(Self.household())
        defer { try? FileManager.default.removeItem(at: url) }
        for backing in [InMemoryLibraryStore(Self.household()) as any LibraryStore, sqlite] {
            let store = CountingStore(backing)
            let model = LibraryModel(store: store)
            await model.refresh()
            let revision = model.contentRevision
            #expect(await store.fullReads == 1)
            #expect(model.collectionBuilds == 1)

            for _ in 0..<5 { await model.refresh() }
            #expect(await store.fullReads == 1, "five refreshes, nothing written")
            #expect(model.collectionBuilds == 1)
            #expect(model.contentRevision == revision)

            // A write that did not go through the model (the record log's merge) is read on the next refresh.
            _ = try await backing.upsertAll([Self.record(MediaIdentifier(9_000, .movie), .watchlist, at: 95_000)])
            await model.refresh()
            #expect(await store.fullReads == 2)
            #expect(model.isInWatchlist(MediaIdentifier(9_000, .movie)))
            #expect(model.contentRevision == revision + 1)
        }
    }

    @Test("Atlas taste fingerprint ignores display hydration but changes with watch state")
    func tasteFingerprintTracksOnlyTaste() async {
        let records = Array(Self.household().prefix(20))
        let original = await LibraryCollections.build(records, allowed: nil, previous: .init())

        var displayHydrated = records
        displayHydrated[0].title = "A newly hydrated title"
        displayHydrated[0].posterPath = "/new-poster.jpg"
        displayHydrated[0].year = 2026
        let display = await LibraryCollections.build(displayHydrated, allowed: nil, previous: original.collections)
        #expect(display.tasteFingerprint == original.tasteFingerprint)

        var watched = displayHydrated
        watched[0].status = Stamped(.watched, at: Self.date(300_000))
        watched[0].watchedAt = Self.date(300_000)
        let taste = await LibraryCollections.build(watched, allowed: nil, previous: display.collections)
        #expect(taste.tasteFingerprint != original.tasteFingerprint)
    }

    @Test("another connection's write to the same file is seen")
    func otherConnectionWrite() async throws {
        let (sqlite, url) = try await Self.sqliteStore(Self.household())
        defer { try? FileManager.default.removeItem(at: url) }
        let model = LibraryModel(store: sqlite)
        await model.refresh()
        let other = try SQLiteLibraryStore(path: url.path)
        try await other.upsert(Self.record(MediaIdentifier(9_001, .movie), .watchlist, at: 95_000))
        await model.refresh()
        #expect(model.isInWatchlist(MediaIdentifier(9_001, .movie)))
    }

    @Test("a film's progress save republishes from that record, without reading the library")
    func progressSaveIsPatched() async throws {
        let (sqlite, url) = try await Self.sqliteStore(Self.household())
        defer { try? FileManager.default.removeItem(at: url) }
        for backing in [InMemoryLibraryStore(Self.household()) as any LibraryStore, sqlite] {
            let store = CountingStore(backing)
            let model = LibraryModel(store: store, now: { Self.date(200_000) })
            await model.refresh()
            let reads = await store.fullReads
            let revision = model.contentRevision

            for step in 1...10 {
                await model.updateProgress(MediaIdentifier(240, .movie), to: 0.3 + Double(step) / 100,
                                           timeSeconds: Double(step) * 30, syncsSoon: false)
            }
            #expect(await store.fullReads == reads, "ten saves, no whole-library read")
            #expect(model.contentRevision == revision + 10)
            #expect(model.continueWatching.first?.progress.value == 0.4)
            #expect(Legacy(model) == Legacy(await backing.allActive()))

            // The next refresh reads the store once, to come back to its revision.
            await model.refresh()
            await model.refresh()
            #expect(await store.fullReads == reads + 1)
        }
    }

    @Test("a save of a title the library does not hold yet reads the library, as before")
    func newTitleSaveRefreshes() async {
        let store = CountingStore(InMemoryLibraryStore(Self.household()))
        let model = LibraryModel(store: store)
        await model.refresh()
        await model.updateProgress(MediaIdentifier(4_001, .movie), to: 0.2)
        #expect(await store.fullReads == 2)
        #expect(model.continueWatching.contains { $0.id == MediaIdentifier(4_001, .movie) })
    }

    /// Before: what a tab switch, the Watchlist's refresh and a film's progress save did on the main thread — the
    /// whole build, with its comparisons. After: the main actor's longest hold over the same calls, the work itself
    /// being off it (or not done at all). Printed (`BENCH`), not asserted.
    @Test("main-actor time at household size, before and after")
    func benchmark() async throws {
        let (sqlite, url) = try await Self.sqliteStore(Self.household())
        defer { try? FileManager.default.removeItem(at: url) }
        let model = LibraryModel(store: sqlite, now: { Self.date(200_000) })
        await model.refresh()
        let active = await sqlite.allActive()
        let clock = ContinuousClock()
        let before = Legacy(model)
        let legacyBuild = clock.measure {
            let next = Legacy(active)
            _ = next.byID != before.byID
            _ = next.watchlist != before.watchlist || next.continueWatching != before.continueWatching
                || next.watched != before.watched
        }
        let changedRefresh = await Self.longestMainHold {
            _ = try? await sqlite.upsertAll([Self.record(MediaIdentifier(9_002, .movie), .watchlist, at: 96_000)])
            await model.refresh()
        }
        let unchangedRefresh = await Self.longestMainHold { await model.refresh() }
        let save = await Self.longestMainHold {
            await model.updateProgress(MediaIdentifier(250, .movie), to: 0.5, timeSeconds: 900, syncsSoon: false)
        }
        print("BENCH library refresh (1,300 records, 600 watched): before \(Self.ms(legacyBuild)) ms on the main "
              + "thread per refresh; after, a changed refresh holds it \(Self.ms(changedRefresh)) ms at most, an "
              + "unchanged one \(Self.ms(unchangedRefresh)) ms (no read, no build)")
        print("BENCH tab switch: before a full refresh (\(Self.ms(legacyBuild)) ms on the main thread); after none")
        print("BENCH film progress save: before a full refresh (\(Self.ms(legacyBuild)) ms on the main thread); after "
              + "the main actor's longest hold is \(Self.ms(save)) ms (one record patched, built off it)")
    }

    /// The longest the main actor went without running a waiting job while `work` ran: a ticker on the main actor
    /// notes each gap between its turns.
    private static func longestMainHold(_ work: @escaping @MainActor () async -> Void) async -> Duration {
        let done = Box()
        let ticker = Task { @MainActor in
            var longest = Duration.zero
            var last = ContinuousClock.now
            while !done.value {
                await Task.yield()
                let now = ContinuousClock.now
                longest = max(longest, last.duration(to: now))
                last = now
            }
            return longest
        }
        await work()
        done.value = true
        return await ticker.value
    }

    @MainActor private final class Box { var value = false }

    private static func ms(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.2f", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
    }
}

private extension MediaIdentifier {
    /// A bare item for this id, as a card passes one to the library.
    var placeholder: MediaItem {
        MediaItem(identifier: self, title: "T\(id.rawValue)", overview: "", posterPath: "/t\(id.rawValue).jpg",
                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }
}
