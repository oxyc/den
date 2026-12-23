import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("SeriesAvailability — the one episode a series poster asks about")
struct SeriesAvailabilityTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)   // 2026-05-28
    private let utc = TimeZone(identifier: "UTC")!
    private func days(_ n: Double) -> Date { now.addingTimeInterval(n * 86_400) }

    @Test("a new episode wins, then the Continue Watching entry, then S1E1")
    func order() {
        let new = EpisodeCoord(season: 3, episode: 1)
        let next = EpisodeCoord(season: 2, episode: 4)
        #expect(SeriesAvailability.episode(newEpisode: new, continuing: next, continuingIsOut: true,
                                           firstAired: days(-900), now: now, timeZone: utc) == new)
        #expect(SeriesAvailability.episode(newEpisode: nil, continuing: next, continuingIsOut: true,
                                           firstAired: days(-900), now: now, timeZone: utc) == next)
        #expect(SeriesAvailability.episode(newEpisode: nil, continuing: nil, continuingIsOut: true,
                                           firstAired: days(-900), now: now, timeZone: utc)
                == EpisodeCoord(season: 1, episode: 1))
    }

    @Test("an episode not out yet is never asked about, so the poster is not dimmed")
    func notOut() {
        // Caught up, waiting on the next episode: no S1E1 fallback either.
        #expect(SeriesAvailability.episode(newEpisode: nil, continuing: EpisodeCoord(season: 2, episode: 5),
                                           continuingIsOut: false, firstAired: days(-900), now: now,
                                           timeZone: utc) == nil)
        // A series that has not started airing — including one due within the week.
        #expect(SeriesAvailability.episode(newEpisode: nil, continuing: nil, continuingIsOut: true,
                                           firstAired: days(3), now: now, timeZone: utc) == nil)
        #expect(SeriesAvailability.episode(newEpisode: nil, continuing: nil, continuingIsOut: true,
                                           firstAired: days(60), now: now, timeZone: utc) == nil)
        // Today counts as out; no date is treated as aired, as for a film.
        #expect(SeriesAvailability.episode(newEpisode: nil, continuing: nil, continuingIsOut: true,
                                           firstAired: now, now: now, timeZone: utc) != nil)
        #expect(SeriesAvailability.episode(newEpisode: nil, continuing: nil, continuingIsOut: true,
                                           firstAired: nil, now: now, timeZone: utc) != nil)
    }

    @Test("the cache key names the episode for a series and keeps a film's key as it was")
    func keys() {
        #expect(SeriesAvailability.cacheKey(MediaIdentifier(550, .movie), episode: nil) == "movie-550")
        #expect(SeriesAvailability.cacheKey(MediaIdentifier(550, .movie), episode: EpisodeCoord(season: 1, episode: 1))
                == "movie-550")
        #expect(SeriesAvailability.cacheKey(MediaIdentifier(233_351, .tv), episode: EpisodeCoord(season: 1, episode: 2))
                == "tv-233351-s1e2")
    }

    @Test("a verdict is given only by a confirmed answer")
    func verdicts() {
        #expect(StreamAvailabilityState(.confirmedEmpty) == .unavailable)
        #expect(StreamAvailabilityState(.streams([], caveat: .none)) == .available)
        #expect(StreamAvailabilityState(.undetermined) == .unknown)
        #expect(StreamAvailabilityState(.noIMDb) == .unknown)
        #expect(StreamAvailabilityState(.sourcesUnanswered(1)) == .unknown)
    }
}

@MainActor
@Suite("TitleAvailability — series verdicts by episode")
struct TitleAvailabilityTests {
    private final class Asked: @unchecked Sendable {
        private let probes = Mutex<[String]>([])
        var all: [String] { probes.withLock { $0 } }
        func note(_ id: MediaIdentifier, _ episode: EpisodeCoord?) {
            probes.withLock { $0.append(SeriesAvailability.cacheKey(id, episode: episode)) }
        }
    }

    private func cache() -> DiskCacheStore {
        DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-\(UUID().uuidString)"))
    }

    private final class Answers: @unchecked Sendable {
        private struct State {
            var values: [MediaIdentifier: StreamAvailabilityState] = [:]
            var requests = 0
        }
        private let state = Mutex(State())

        var requests: Int { state.withLock { $0.requests } }
        func set(_ value: StreamAvailabilityState, for id: MediaIdentifier) {
            state.withLock { $0.values[id] = value }
        }
        func answer(_ id: MediaIdentifier) -> StreamAvailabilityState {
            state.withLock {
                $0.requests += 1
                return $0.values[id] ?? .unknown
            }
        }
    }

    private actor CountingCache: TitleAvailabilityCache {
        struct Counts: Sendable {
            let reads: Int
            let writes: Int
            let clears: Int
        }

        let store: DiskCacheStore
        private var reads = 0
        private var writes = 0
        private var clears = 0
        private var holdClear = false
        private var clearBegan = false
        private var clearStartedWaiters: [CheckedContinuation<Void, Never>] = []
        private var clearRelease: CheckedContinuation<Void, Never>?
        private var holdWrite = false
        private var writeBegan = false
        private var writeStartedWaiters: [CheckedContinuation<Void, Never>] = []
        private var writeRelease: CheckedContinuation<Void, Never>?

        init(store: DiskCacheStore) { self.store = store }

        func availabilityEntry(for key: String) async -> DiskCacheStore.Cached? {
            reads += 1
            return await store.freshEntry(for: key)
        }

        func storeAvailability(_ data: Data, for key: String, ttl: TimeInterval) async {
            if holdWrite {
                writeBegan = true
                let waiters = writeStartedWaiters
                writeStartedWaiters.removeAll()
                waiters.forEach { $0.resume() }
                await withCheckedContinuation { writeRelease = $0 }
                holdWrite = false
            }
            guard !Task.isCancelled else { return }
            writes += 1
            await store.store(data, for: key, ttl: ttl)
        }

        func clearAvailability() async {
            clears += 1
            if holdClear {
                clearBegan = true
                let waiters = clearStartedWaiters
                clearStartedWaiters.removeAll()
                waiters.forEach { $0.resume() }
                await withCheckedContinuation { clearRelease = $0 }
                holdClear = false
            }
            await store.clear()
        }

        func counts() -> Counts { Counts(reads: reads, writes: writes, clears: clears) }
        func holdNextClear() { holdClear = true }
        func holdNextWrite() { holdWrite = true }

        func untilClearStarts() async {
            if clearBegan { return }
            await withCheckedContinuation { clearStartedWaiters.append($0) }
        }

        func releaseClear() {
            clearRelease?.resume()
            clearRelease = nil
        }

        func untilWriteStarts() async {
            if writeBegan { return }
            await withCheckedContinuation { writeStartedWaiters.append($0) }
        }

        func untilWrites(_ expected: Int) async {
            while writes < expected { await Task.yield() }
        }

        func releaseWrite() {
            writeRelease?.resume()
            writeRelease = nil
        }
    }

    private final class AuthorityBox: @unchecked Sendable {
        private let value: Mutex<String>
        init(_ value: String) { self.value = Mutex(value) }
        var current: String {
            get { value.withLock { $0 } }
            set { value.withLock { $0 = newValue } }
        }
    }

    private actor HeldAuthoritySource {
        private var requests = 0
        private var firstContinuation: CheckedContinuation<StreamAvailabilityState, Never>?

        func answer() async -> StreamAvailabilityState {
            requests += 1
            if requests == 1 {
                return await withCheckedContinuation { firstContinuation = $0 }
            }
            return .available
        }

        func waitUntilHeld() async {
            while firstContinuation == nil { await Task.yield() }
        }

        func releaseFirst(_ answer: StreamAvailabilityState) {
            firstContinuation?.resume(returning: answer)
            firstContinuation = nil
        }

        func requestCount() -> Int { requests }
    }

    private static let familjenAndersson = MediaIdentifier(233_351, .tv)

    /// Familjen Andersson (TMDB tv 233351, IMDb tt28784095): every stream list it gets is empty. Resolved through
    /// the real resolver and addon client, with only the transport stubbed.
    @Test("Familjen Andersson — every stream list empty — is dimmed, asked once at its episode")
    func familjenAndersson() async {
        struct IMDb: ExternalIDSource {
            func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs { ExternalIDs(imdb: IMDbID("tt28784095")) }
        }
        let http = MockHTTPClient().on("/stream/", .ok(Data(#"{"streams":[]}"#.utf8)))
        let addon = AddonClient(httpClient: http, baseURL: URL(string: "https://scout.example/cfg")!)
        let resolver = AddonResolver(addons: [addon], idResolver: IDResolver(source: IMDb()))
        let availability = TitleAvailability(cache: cache()) { id, episode in
            StreamAvailabilityState(await resolver.resolveOutcome(id, season: episode?.season, episode: episode?.episode))
        }
        let episode = SeriesAvailability.episode(newEpisode: nil, continuing: nil, continuingIsOut: true,
                                                 firstAired: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(episode == EpisodeCoord(season: 1, episode: 1))
        #expect(await availability.isAvailable(Self.familjenAndersson, episode: episode) == false)
        #expect(availability.cachedVerdict(Self.familjenAndersson, episode: episode) == false)
        #expect(await availability.isAvailable(Self.familjenAndersson, episode: episode) == false)
        // One list search — the stream list, never a play link — and the memo answers the second ask.
        #expect(http.requestedURLs == ["https://scout.example/cfg/stream/series/tt28784095%3A1%3A1.json"])
    }

    @Test("a series without an episode asks nothing; moving on to another episode asks again")
    func byEpisode() async {
        let asked = Asked()
        let availability = TitleAvailability(cache: cache()) { id, episode in
            asked.note(id, episode)
            return episode?.episode == 1 ? .unavailable : .available
        }
        let id = Self.familjenAndersson
        #expect(await availability.isAvailable(id) == nil)
        #expect(await availability.isAvailable(id, episode: EpisodeCoord(season: 1, episode: 1)) == false)
        #expect(await availability.isAvailable(id, episode: EpisodeCoord(season: 1, episode: 2)) == true)
        #expect(asked.all == ["tv-233351-s1e1", "tv-233351-s1e2"])
    }

    @Test("a transient failure is unknown and not cached; confirm heals a stale dim")
    func unknownAndConfirm() async {
        let asked = Asked()
        let availability = TitleAvailability(cache: cache()) { id, episode in
            asked.note(id, episode)
            return .unknown
        }
        let episode = EpisodeCoord(season: 1, episode: 1)
        #expect(await availability.isAvailable(Self.familjenAndersson, episode: episode) == nil)
        #expect(await availability.isAvailable(Self.familjenAndersson, episode: episode) == nil)
        #expect(asked.all.count == 2, "an unknown is asked again")
        availability.confirm(Self.familjenAndersson, episode: episode, available: true)
        #expect(await availability.isAvailable(Self.familjenAndersson, episode: episode) == true)
        #expect(asked.all.count == 2, "a confirmed verdict answers without asking")
    }

    @Test("one live instance expires negative and positive memos at their persisted deadlines")
    func asymmetricExpiry() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-expiry-\(UUID().uuidString)"), time: clock))
        let answers = Answers()
        let negative = MediaIdentifier(550, .movie)
        let positive = MediaIdentifier(551, .movie)
        answers.set(.unavailable, for: negative)
        answers.set(.available, for: positive)
        let availability = TitleAvailability(cache: counted, time: clock) { id, _ in answers.answer(id) }

        #expect(await availability.isAvailable(negative) == false)
        #expect(await availability.isAvailable(negative) == false)
        clock.advance(by: TitleAvailability.unavailableTTL)
        #expect(availability.cachedVerdict(negative) == nil)
        answers.set(.available, for: negative)
        #expect(await availability.isAvailable(negative) == true)

        #expect(await availability.isAvailable(positive) == true)
        clock.advance(by: TitleAvailability.availableTTL - 1)
        #expect(availability.cachedVerdict(positive) == true)
        clock.advance(by: 1)
        #expect(availability.cachedVerdict(positive) == nil)
        answers.set(.unavailable, for: positive)
        #expect(await availability.isAvailable(positive) == false)

        let counts = await counted.counts()
        #expect(answers.requests == 4, "each initial/expired verdict performs exactly one source request")
        #expect(counts.reads == 4, "memo hits do not touch disk; each initial/expired verdict does")
        #expect(counts.writes == 4)
    }

    @Test("disk reuse is durable only for the exact viewer and add-on authority")
    func authorityAndDurability() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-authority-\(UUID().uuidString)"), time: clock))
        let answers = Answers()
        let id = MediaIdentifier(550, .movie)
        let scope = AuthorityBox(TitleAvailability.authority(viewer: "profile-a", addons: ["addon-a"]))
        answers.set(.unavailable, for: id)
        let first = TitleAvailability(
            cache: counted,
            time: clock,
            authority: { scope.current },
            check: { id, _ in answers.answer(id) }
        )
        #expect(await first.isAvailable(id) == false)

        answers.set(.available, for: id)
        let relaunched = TitleAvailability(
            cache: counted,
            time: clock,
            authority: { scope.current },
            check: { id, _ in answers.answer(id) }
        )
        #expect(await relaunched.isAvailable(id) == false, "the same authority reads the durable verdict")
        #expect(answers.requests == 1)

        let firstAuthority = relaunched.captureAuthority()
        scope.current = TitleAvailability.authority(viewer: "profile-b", addons: ["addon-a"])
        #expect(relaunched.cachedVerdict(id) == nil)
        #expect(await relaunched.isAvailable(id) == true)
        #expect(answers.requests == 2, "a replacement viewer cannot consume the previous viewer's disk entry")
        relaunched.confirm(id, available: false, authority: firstAuthority)
        #expect(relaunched.cachedVerdict(id) == true,
                "a late authoritative result captured by the prior viewer cannot replace the active viewer")

        #expect(TitleAvailability.authority(viewer: "profile-b", addons: ["a", "b"])
                == TitleAvailability.authority(viewer: "profile-b", addons: ["b", "a"]))
        #expect(TitleAvailability.authority(viewer: "profile-b", addons: ["a"])
                != TitleAvailability.authority(viewer: "profile-b", addons: ["b"]))
    }

    @Test("viewer rotation rejects a held old result without clearing or writing its authority")
    func heldViewerRotation() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-viewer-rotation-\(UUID().uuidString)"), time: clock))
        let scope = AuthorityBox(TitleAvailability.authority(viewer: "profile-a", addons: ["addon-a"]))
        let source = HeldAuthoritySource()
        let id = MediaIdentifier(550, .movie)
        var recorded: [(Bool, Bool)] = []
        let availability = TitleAvailability(
            cache: counted,
            record: { _, available, fresh in recorded.append((available, fresh)) },
            time: clock,
            authority: { scope.current },
            check: { _, _ in await source.answer() }
        )

        let stale = Task { await availability.isAvailable(id) }
        await source.waitUntilHeld()
        scope.current = TitleAvailability.authority(viewer: "profile-b", addons: ["addon-a"])
        availability.rotateAuthority()
        let afterRotation = await counted.counts()
        #expect(afterRotation.writes == 0 && afterRotation.clears == 0,
                "viewer rotation is memory-only and never clears the shared authority-keyed directory")

        let current = Task { await availability.isAvailable(id) }
        #expect(await current.value == true)
        await source.releaseFirst(.unavailable)
        #expect(await stale.value == nil, "the invalidated caller must not receive its old source result")
        #expect(await source.requestCount() == 2, "the replacement authority performs exactly one valid request")
        #expect(recorded.count == 1 && recorded.first?.0 == true && recorded.first?.1 == true,
                "only the replacement result is recorded")

        let completed = await counted.counts()
        #expect(completed.writes == 1 && completed.clears == 0,
                "only the replacement result is persisted, without a viewer-only clear")
        let relaunched = TitleAvailability(
            cache: counted,
            time: clock,
            authority: { scope.current },
            check: { _, _ in .unavailable }
        )
        #expect(await relaunched.isAvailable(id) == true, "only the replacement authority's verdict is durable")
        #expect(await source.requestCount() == 2)
        await assertHeldPersistRotation()
        await assertSharedWaiterSurvivesOwnerCleanup()
        await assertConfirmFencesHeldWaiters()
        await assertStaleConfirmCannotReplaceCurrentAuthority()
    }

    private func assertHeldPersistRotation() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-held-persist-\(UUID().uuidString)"), time: clock))
        let answers = Answers()
        let id = MediaIdentifier(550, .movie)
        let scope = AuthorityBox(TitleAvailability.authority(viewer: "profile-a", addons: ["addon-a"]))
        answers.set(.unavailable, for: id)
        var recorded: [Bool] = []
        let availability = TitleAvailability(
            cache: counted,
            record: { _, available, _ in recorded.append(available) },
            time: clock,
            authority: { scope.current },
            check: { id, _ in answers.answer(id) }
        )

        await counted.holdNextWrite()
        let stale = Task { await availability.isAvailable(id) }
        await counted.untilWriteStarts()
        scope.current = TitleAvailability.authority(viewer: "profile-b", addons: ["addon-a"])
        availability.rotateAuthority()
        answers.set(.available, for: id)
        let current = Task { await availability.isAvailable(id) }
        await counted.releaseWrite()

        #expect(await stale.value == nil)
        #expect(await current.value == true)
        #expect(answers.requests == 2, "the replacement authority performs exactly one valid request")
        #expect(recorded == [true], "the invalidated negative never reaches the unscoped film record")
        let completed = await counted.counts()
        #expect(completed.writes == 1 && completed.clears == 0,
                "the cancelled old persist is not committed; only the replacement result is durable")
    }

    private func assertSharedWaiterSurvivesOwnerCleanup() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-shared-waiter-\(UUID().uuidString)"), time: clock))
        let source = HeldAuthoritySource()
        let id = MediaIdentifier(551, .movie)
        var recorded: [Bool] = []
        let joins = InFlightJoinCount()
        let availability = TitleAvailability(
            cache: counted, record: { _, available, _ in recorded.append(available) },
            time: clock,
            observeInFlightJoin: { _, _ in joins.add() }, check: { _, _ in await source.answer() }
        )

        await counted.holdNextWrite()
        let owner = Task { await availability.isAvailable(id) }
        await source.waitUntilHeld()
        let waiters = (0..<3).map { _ in Task { await availability.isAvailable(id) } }
        while joins.count < 3 { await Task.yield() }
        await source.releaseFirst(.available)
        await counted.untilWriteStarts()
        for waiter in waiters {
            #expect(await waiter.value == true,
                    "every valid coalesced waiter keeps the verdict after the owner removes its in-flight slot")
        }
        await counted.releaseWrite()
        #expect(await owner.value == true)
        #expect(await source.requestCount() == 1, "owner and all waiters issue exactly one authoritative request")
        #expect(recorded == [true], "only the owner records the shared result")
        let completed = await counted.counts()
        #expect(completed.writes == 1 && completed.clears == 0)
    }

    private func assertConfirmFencesHeldWaiters() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-confirm-fence-\(UUID().uuidString)"), time: clock))
        let source = HeldAuthoritySource()
        let id = MediaIdentifier(552, .movie)
        var recorded: [Bool] = []
        let joins = InFlightJoinCount()
        let availability = TitleAvailability(
            cache: counted, record: { _, available, _ in recorded.append(available) },
            time: clock,
            observeInFlightJoin: { _, _ in joins.add() }, check: { _, _ in await source.answer() }
        )

        let owner = Task { await availability.isAvailable(id) }
        await source.waitUntilHeld()
        let waiter = Task { await availability.isAvailable(id) }
        while joins.count < 1 { await Task.yield() }
        availability.confirm(id, available: false, authority: availability.captureAuthority())
        await source.releaseFirst(.available)

        #expect(await owner.value == nil)
        #expect(await waiter.value == nil,
                "a coalesced waiter cannot return a source verdict replaced by an authoritative confirm")
        #expect(availability.cachedVerdict(id) == false)
        #expect(await source.requestCount() == 1)
        await counted.untilWrites(1)
        #expect(recorded == [false], "only the authoritative replacement is recorded")
        let completed = await counted.counts()
        #expect(completed.writes == 1 && completed.clears == 0)
    }

    private func assertStaleConfirmCannotReplaceCurrentAuthority() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-stale-confirm-\(UUID().uuidString)"), time: clock))
        let scope = AuthorityBox(TitleAvailability.authority(viewer: "profile-a", addons: ["addon-a"]))
        let id = MediaIdentifier(553, .movie)
        var recorded: [Bool] = []
        let availability = TitleAvailability(
            cache: counted,
            record: { _, available, _ in recorded.append(available) },
            time: clock,
            authority: { scope.current },
            check: { _, _ in .unknown }
        )

        let staleAuthority = availability.captureAuthority()
        scope.current = TitleAvailability.authority(viewer: "profile-b", addons: ["addon-a"])
        availability.rotateAuthority()
        availability.confirm(id, available: false, authority: staleAuthority)
        #expect(availability.cachedVerdict(id) == nil)
        #expect(recorded.isEmpty, "a confirm from the replaced authority cannot poison the active scope")
        var counts = await counted.counts()
        #expect(counts.writes == 0 && counts.clears == 0)

        let currentAuthority = availability.captureAuthority()
        availability.confirm(id, available: true, authority: currentAuthority)
        await counted.untilWrites(1)
        #expect(availability.cachedVerdict(id) == true)
        #expect(recorded == [true])
        counts = await counted.counts()
        #expect(counts.writes == 1 && counts.clears == 0,
                "only the active authority confirm is persisted, without a replacement-only clear")
    }

    @Test("addon invalidation holds reads and the replacement write until disk clear finishes")
    func heldInvalidation() async {
        let clock = TestTimeSource()
        let counted = CountingCache(store: DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("title-availability-clear-\(UUID().uuidString)"), time: clock))
        let answers = Answers()
        let id = MediaIdentifier(550, .movie)
        answers.set(.unavailable, for: id)
        let availability = TitleAvailability(cache: counted, time: clock) { id, _ in answers.answer(id) }
        #expect(await availability.isAvailable(id) == false)

        await counted.holdNextClear()
        answers.set(.available, for: id)
        availability.invalidateAll()
        let replacement = Task { await availability.isAvailable(id) }
        await counted.untilClearStarts()
        #expect(answers.requests == 1, "the replacement source check is held behind the clear")
        let held = await counted.counts()
        #expect(held.reads == 1 && held.writes == 1 && held.clears == 1)

        await counted.releaseClear()
        #expect(await replacement.value == true)
        let completed = await counted.counts()
        #expect(answers.requests == 2)
        #expect(completed.reads == 2 && completed.writes == 2 && completed.clears == 1)

        answers.set(.unavailable, for: id)
        let relaunched = TitleAvailability(cache: counted, time: clock) { id, _ in answers.answer(id) }
        #expect(await relaunched.isAvailable(id) == true, "the post-clear verdict is the durable one")
        #expect(answers.requests == 2)
    }

    @Test("an addon-set change forgets every verdict, so the next ask goes to the new addons")
    func invalidate() async {
        let asked = Asked()
        let availability = TitleAvailability(cache: cache()) { id, episode in
            asked.note(id, episode)
            return .unavailable
        }
        let episode = EpisodeCoord(season: 1, episode: 1)
        #expect(await availability.isAvailable(Self.familjenAndersson, episode: episode) == false)
        availability.invalidateAll()
        #expect(availability.cachedVerdict(Self.familjenAndersson, episode: episode) == nil)
        #expect(availability.cachedVerdict(MediaIdentifier(1, .person)) == nil)
        _ = await availability.isAvailable(MediaIdentifier(550, .movie))
        #expect(asked.all == ["tv-233351-s1e1", "movie-550"])
    }

    @Test("only a film's verdict is recorded (a series is dimmed, never hidden)")
    func recordsFilmsOnly() async {
        var recorded: [MediaIdentifier] = []
        let availability = TitleAvailability(cache: cache(), record: { id, _, _ in recorded.append(id) },
                                             check: { _, _ in .unavailable })
        _ = await availability.isAvailable(MediaIdentifier(550, .movie))
        _ = await availability.isAvailable(Self.familjenAndersson, episode: EpisodeCoord(season: 1, episode: 1))
        #expect(recorded == [MediaIdentifier(550, .movie)])
    }
}
