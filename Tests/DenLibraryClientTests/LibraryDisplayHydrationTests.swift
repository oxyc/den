import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing

/// Display hydration on launch: the titles whose display is incomplete, or not yet admitted by a Kid profile's gate.
/// On a phone it was 25 detail lookups one after another, each followed by its own SQLite commit — 3.4 s over the LAN
/// and four times that on cellular — and it ran again on every launch for titles TMDB has no rating for yet.
@MainActor
@Suite("Library display hydration")
struct LibraryDisplayHydrationTests {
    @Test("display lookups overlap, a bounded few at a time")
    func lookupsOverlap() async {
        let model = LibraryModel(store: InMemoryLibraryStore(Self.records(25, complete: false)))
        let probe = Probe()
        model.resolveDisplay = { id in
            await probe.enter(id)
            try? await Task.sleep(for: .milliseconds(20))
            probe.leave()
            return Self.item(id, voteAverage: 7)
        }
        await model.refresh(waitForDisplay: true)
        #expect(probe.asked.count == 25)
        #expect(probe.peak > 1, "one lookup at a time is the old waterfall")
        #expect(probe.peak <= LibraryModel.displayLookupWidth)
        #expect(model.watchlist.count == 25)
    }

    /// TMDB has no rating yet for an unreleased film, so its record stays incomplete. It was looked up, and written
    /// back unchanged, on every launch; each write moved the store's revision, which made the next library push stage
    /// the whole library again.
    @Test("an unreleased film is looked up once a day, not every launch, and its rating shows the day it has one")
    func unreleasedFilmOncePerDay() async throws {
        let store = InMemoryLibraryStore(Self.records(20, complete: false, poster: true))
        let clock = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let rating = Shared(0.0)
        func launch() async -> (asked: Int, writes: Int) {
            let model = LibraryModel(store: store, now: { clock.withLock { $0 } })
            let asked = Probe()
            model.resolveDisplay = { id in
                await asked.enter(id); asked.leave()
                return Self.item(id, voteAverage: rating.withLock { $0 })
            }
            let before = await store.revision() ?? 0
            await model.refresh(waitForDisplay: true)
            return (asked.asked.count, (await store.revision() ?? 0) - before)
        }
        let first = await launch()
        #expect(first.asked == 20)
        #expect(first.writes == 20, "each is written once, to remember that TMDB had no rating for it today")
        let sameDay = await launch()
        #expect(sameDay.asked == 0 && sameDay.writes == 0, "an answer that could not have changed is not asked again")
        clock.withLock { $0 = $0.addingTimeInterval(LibraryRecord.incompleteDisplayRecheck - 60) }
        #expect(await launch().asked == 0)
        // Released, and rated: the next day's launch asks again and the badge's rating lands.
        clock.withLock { $0 = $0.addingTimeInterval(120) }
        rating.withLock { $0 = 6.8 }
        #expect(await launch().asked == 20)
        #expect(await store.item(MediaIdentifier(1_000_001, .movie))?.voteAverage == 6.8)
        #expect(await launch().asked == 0, "complete now, so never looked up again")
    }

    @Test("a nameless record is looked up at every launch until it has a name")
    func namelessAlwaysLookedUp() async {
        var bare = Self.records(1, complete: false)[0]
        bare.title = ""
        bare.displayCheckedAt = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(bare.needsDisplayLookup(at: Date(timeIntervalSince1970: 1_800_000_001)))
    }

    @Test("every hydrated title is written in one transaction")
    func oneWrite() async {
        let store = CountingStore(Self.records(25, complete: false))
        let model = LibraryModel(store: store)
        model.resolveDisplay = { id in Self.item(id, voteAverage: 7) }
        await model.refresh(waitForDisplay: true)
        #expect(await store.batches == 1)
        #expect(await store.singles == 0)
        #expect(await store.item(MediaIdentifier(1_000_001, .movie))?.voteAverage == 7)
        #expect(model.watchlist.count == 25)
    }

    /// A Kid profile admits a title only on exact approval or fresh Atlas evidence, asked per title on each pass. A
    /// record whose display is complete needs that admission alone, not its detail fetched and written again.
    @Test("a Kid profile's gate decides each title, and only incomplete ones are fetched")
    func kidGatePerTitle() async throws {
        let admitted = MediaIdentifier(1_000_001, .movie)   // complete; Atlas admits it
        let refused = MediaIdentifier(1_000_002, .movie)    // complete; Atlas refuses it
        let bare = MediaIdentifier(1_000_003, .movie)       // incomplete; Atlas admits it
        var records = Self.records(2, complete: true)
        records += Self.records(1, complete: false, from: 3)
        let store = CountingStore(records)
        let model = LibraryModel(store: store)
        let fetched = Probe()
        let rated = Probe()
        let resolver = PairedTitleMetadataResolver(
            item: { id in await fetched.enter(id); fetched.leave(); return Self.item(id, voteAverage: 7) },
            maturity: { id, _ in
                await rated.enter(id); rated.leave()
                return AtlasTitleMaturity(
                    minimumAge: id == refused ? 16 : 7, ratings: [], eligible: id != refused
                )
            }
        )
        resolver.present(model)
        _ = resolver.activateKid(identity: "kid", policy: .init(maximumAge: 9, unknownRatings: .block), approved: [])
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        await model.refresh(waitForDisplay: true)

        #expect(Set(rated.asked) == [admitted, refused, bare], "the gate is asked about every title it holds back")
        #expect(fetched.asked == [bare], "only the incomplete record is fetched")
        #expect(Set(model.watchlist.map(\.id)) == [admitted, bare])
        #expect(await store.batches == 1, "the one fetched answer is the one write")
    }

    // MARK: - Fixtures

    /// Listed films. Complete ones have a title, poster and rating; incomplete ones lack the rating, and the poster
    /// too unless `poster`.
    static func records(_ count: Int, complete: Bool, poster: Bool = false, from first: Int = 1) -> [LibraryRecord] {
        (first..<(first + count)).map { n in
            let base = LibraryRecord(
                id: MediaIdentifier(1_000_000 + n, .movie), addedAt: Date(timeIntervalSince1970: Double(n)),
                title: "Title \(1_000_000 + n)", posterPath: complete || poster ? "/\(1_000_000 + n).jpg" : nil,
                voteAverage: complete ? 6 : nil, at: Date(timeIntervalSince1970: 0)
            )
            return LibraryStateMachine.addToWatchlist(base, at: Date(timeIntervalSince1970: Double(n)))
        }
    }

    nonisolated static func item(_ id: MediaIdentifier, voteAverage: Double) -> MediaItem {
        MediaItem(identifier: id, title: "Title \(id.id.rawValue)", overview: "", posterPath: "/\(id.id.rawValue).jpg",
                  backdropPath: nil, voteAverage: voteAverage, releaseDate: nil)
    }
}

/// A value tests change while the code under test reads it.
private final class Shared<Value: Sendable>: Sendable {
    private let state: Mutex<Value>
    init(_ value: Value) { state = Mutex(value) }
    func withLock<T>(_ body: (inout Value) -> T) -> T { state.withLock { body(&$0) } }
}

/// Which ids were asked about, and the most lookups in flight at once.
private final class Probe: Sendable {
    private let state = Mutex((asked: [MediaIdentifier](), now: 0, peak: 0))

    func enter(_ id: MediaIdentifier) async {
        state.withLock {
            $0.asked.append(id)
            $0.now += 1
            $0.peak = max($0.peak, $0.now)
        }
    }

    func leave() { state.withLock { $0.now -= 1 } }
    var asked: [MediaIdentifier] { state.withLock(\.asked) }
    var peak: Int { state.withLock(\.peak) }
}

/// An in-memory store that counts fenced writes: one record at a time, and whole batches.
private actor CountingStore: RuntimeFencedLibraryStore {
    private let backing: InMemoryLibraryStore
    private(set) var singles = 0
    private(set) var batches = 0

    init(_ seed: [LibraryRecord]) { backing = InMemoryLibraryStore(seed) }

    func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        singles += 1
        return try await backing.upsert(item, fence: fence, token: token)
    }

    func upsertAll(_ items: [LibraryRecord], fence: LibraryRuntimeWriteFence,
                   token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        batches += 1
        for item in items {
            guard try await backing.upsert(item, fence: fence, token: token) else { return false }
        }
        return true
    }

    func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await backing.commit(item, events: events, fence: fence, token: token)
    }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await backing.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
    func allActive() async -> [LibraryRecord] { await backing.allActive() }
    func activeRecords(unlessAt revision: Int?) async -> LibraryActiveRead {
        await backing.activeRecords(unlessAt: revision)
    }
    func revision() async -> Int? { await backing.revision() }
    func durableRevision() async -> Int? { await backing.durableRevision() }
    func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
    func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
}
