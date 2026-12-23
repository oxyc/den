import DenKit
import Foundation
import Synchronization
import Testing
@testable import Den

/// Regression net for the availability pipeline — the area that broke repeatedly:
/// transient failures must NOT hide titles, the hide-list must persist + expire at 24h,
/// and dead-stream identity must survive RD URL regeneration.
@MainActor
@Suite("StreamAvailability — never hide on a transient failure")
struct StreamAvailabilityTests {
    private final class Clock: TimeSource, @unchecked Sendable {
        private let value = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
        var now: Date { value.withLock { $0 } }
        func advance(_ interval: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(interval) } }
    }

    /// Event-driven coordination for held availability checks. Every wait owns a short deadline and reports both
    /// event streams, so a broken fixture or missing dedup join fails at the exact boundary instead of consuming the
    /// suite-wide minute with no state.
    private final class AvailabilityEvents: @unchecked Sendable {
        enum Event: Sendable, Equatable {
            case sourceRequest(MediaIdentifier)
            case inFlightJoin(MediaIdentifier)

            var description: String {
                switch self {
                case .sourceRequest(let id): "a source request for \(AvailabilityEvents.label(id))"
                case .inFlightJoin(let id): "an in-flight join for \(AvailabilityEvents.label(id))"
                }
            }
        }

        struct Snapshot: Sendable, CustomStringConvertible {
            let sourceRequests: [String]
            let inFlightJoins: [String]

            var description: String {
                "sourceRequests=\(sourceRequests), inFlightJoins=\(inFlightJoins)"
            }
        }

        struct WaitFailure: Error, Sendable, CustomStringConvertible {
            let expected: String
            let timeout: Duration
            let observed: Snapshot

            var description: String {
                "Timed out after \(timeout) waiting for \(expected); observed \(observed)"
            }
        }

        private struct State {
            var sourceRequests: [MediaIdentifier] = []
            var inFlightJoins: [MediaIdentifier] = []
        }

        private let state = Mutex(State())
        private let stream: AsyncStream<Event>
        private let continuation: AsyncStream<Event>.Continuation

        init() {
            let events = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
            stream = events.stream
            continuation = events.continuation
        }

        func sourceRequested(_ id: MediaIdentifier) {
            state.withLock { $0.sourceRequests.append(id) }
            continuation.yield(.sourceRequest(id))
        }

        func joinedInFlight(_ id: MediaIdentifier) {
            state.withLock { $0.inFlightJoins.append(id) }
            continuation.yield(.inFlightJoin(id))
        }

        func wait(for expected: Event, timeout: Duration = .seconds(5)) async throws {
            guard !isSatisfied(expected) else { return }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [stream] in
                    for await event in stream where event == expected {
                        return
                    }
                    throw CancellationError()
                }
                group.addTask { [weak self] in
                    try await Task.sleep(for: timeout)
                    throw WaitFailure(expected: expected.description, timeout: timeout,
                                      observed: self?.snapshot() ?? Snapshot(sourceRequests: [], inFlightJoins: []))
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }

        private func isSatisfied(_ event: Event) -> Bool {
            state.withLock { state in
                switch event {
                case .sourceRequest(let id): state.sourceRequests.contains(id)
                case .inFlightJoin(let id): state.inFlightJoins.contains(id)
                }
            }
        }

        private func snapshot() -> Snapshot {
            state.withLock { state in
                Snapshot(sourceRequests: state.sourceRequests.map(Self.label),
                         inFlightJoins: state.inFlightJoins.map(Self.label))
            }
        }

        private static func label(_ id: MediaIdentifier) -> String {
            "\(id.mediaType.rawValue)-\(id.id.rawValue)"
        }
    }

    private final class MutableSources: SourcesProviding, @unchecked Sendable {
        private struct State {
            var answers: [MediaIdentifier: [StreamAvailabilityState]] = [:]
            var requests: [MediaIdentifier] = []
        }
        private let state = Mutex(State())
        var requests: [MediaIdentifier] { state.withLock { $0.requests } }

        func respond(_ answers: [StreamAvailabilityState], to id: MediaIdentifier) {
            state.withLock { $0.answers[id] = answers }
        }
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState {
            state.withLock {
                $0.requests.append(id)
                guard var answers = $0.answers[id], !answers.isEmpty else { return .unknown }
                let answer = answers.count == 1 ? answers[0] : answers.removeFirst()
                $0.answers[id] = answers
                return answer
            }
        }
    }

    private struct StubSources: SourcesProviding {
        let state: StreamAvailabilityState
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { state }
    }

    private func make(_ state: StreamAvailabilityState) -> (StreamAvailability, UnavailableTitlesStore) {
        let store = UnavailableTitlesStore(defaults: UserDefaults(suiteName: "avail-\(UUID().uuidString)")!)
        let cache = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("avail-\(UUID().uuidString)"))
        return (StreamAvailability(sources: StubSources(state: state), cache: cache, unavailable: store), store)
    }

    @Test("confirmed empty → false + hidden")
    func test_unavailable() async {
        let (availability, store) = make(.unavailable)
        let id = MediaIdentifier(550, .movie)
        #expect(await availability.isAvailable(id) == false)
        #expect(store.isUnavailable(id))
    }

    @Test("undetermined (addon failure / no imdb) → nil + NOT hidden")
    func test_unknownNeverHides() async {
        let (availability, store) = make(.unknown)
        let id = MediaIdentifier(551, .movie)
        #expect(await availability.isAvailable(id) == nil)
        #expect(!store.isUnavailable(id))   // the regression: a network blip must not bury content
    }

    @Test("available → true + clears any prior hide")
    func test_availableClears() async {
        let (availability, store) = make(.available)
        let id = MediaIdentifier(552, .movie)
        store.markUnavailable(id)
        #expect(await availability.isAvailable(id) == true)
        #expect(!store.isUnavailable(id))
    }

    @Test("the app boundary expires both verdicts, heals hides, and retries a transient failure")
    func test_expiryAndRetryAtSourcesBoundary() async {
        let clock = Clock()
        let sources = MutableSources()
        let negative = MediaIdentifier(550, .movie)
        let positive = MediaIdentifier(551, .movie)
        let retry = MediaIdentifier(552, .movie)
        sources.respond([.unavailable, .available], to: negative)
        sources.respond([.available, .unavailable], to: positive)
        sources.respond([.unknown, .available], to: retry)
        let store = UnavailableTitlesStore(defaults: UserDefaults(suiteName: "avail-\(UUID().uuidString)")!)
        let disk = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("avail-expiry-\(UUID().uuidString)"), time: clock)
        let availability = StreamAvailability(sources: sources, cache: disk, unavailable: store, time: clock)

        #expect(await availability.isAvailable(negative) == false)
        #expect(store.isUnavailable(negative))
        #expect(await availability.isAvailable(negative) == false)
        clock.advance(TitleAvailability.unavailableTTL)
        #expect(await availability.isAvailable(negative) == true)
        #expect(!store.isUnavailable(negative), "the positive retry heals the film's hide-store entry")

        #expect(await availability.isAvailable(positive) == true)
        clock.advance(TitleAvailability.availableTTL)
        #expect(await availability.isAvailable(positive) == false)

        #expect(await availability.isAvailable(retry) == nil)
        #expect(!store.isUnavailable(retry), "a failed first attempt never invents an unavailable verdict")
        #expect(await availability.isAvailable(retry) == true)
        #expect(sources.requests == [negative, negative, positive, positive, retry, retry])
    }

    @Test("a series without an episode is not checked (nil)")
    func test_series() async {
        let (availability, _) = make(.unavailable)
        #expect(await availability.isAvailable(MediaIdentifier(100, .tv)) == nil)
    }

    /// Answers a title-level ask "available" and an episode ask "unavailable", so a test can tell which was asked.
    private struct EpisodeSources: SourcesProviding {
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .available }
        func availability(for id: MediaIdentifier, season: Int, episode: Int) async -> StreamAvailabilityState {
            season == 1 && episode == 1 ? .unavailable : .available
        }
    }

    @Test("a series is checked at its episode, dims, and is never hidden")
    func test_seriesEpisode() async {
        let store = UnavailableTitlesStore(defaults: UserDefaults(suiteName: "avail-\(UUID().uuidString)")!)
        let cache = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("avail-\(UUID().uuidString)"))
        let availability = StreamAvailability(sources: EpisodeSources(), cache: cache, unavailable: store)
        let andersson = MediaIdentifier(233_351, .tv)
        #expect(await availability.isAvailable(andersson, episode: EpisodeCoord(season: 1, episode: 1)) == false)
        #expect(!store.isUnavailable(andersson), "a series is dimmed, never hidden from discovery")
        #expect(await availability.isAvailable(andersson, episode: EpisodeCoord(season: 1, episode: 2)) == true)
    }

    /// Parks every availability query until the test releases it, recording the order queries arrive in.
    private final class GatedSources: SourcesProviding, @unchecked Sendable {
        private struct State {
            var asked: [MediaIdentifier] = []
            var parked: [MediaIdentifier: CheckedContinuation<Void, Never>] = [:]
        }
        private let state = Mutex(State())
        private let events: AvailabilityEvents
        var asked: [MediaIdentifier] { state.withLock { $0.asked } }

        init(events: AvailabilityEvents) {
            self.events = events
        }

        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState {
            await withCheckedContinuation { continuation in
                state.withLock {
                    $0.asked.append(id)
                    $0.parked[id] = continuation
                }
                events.sourceRequested(id)
            }
            return .available
        }

        /// Answers `id`'s query once it has arrived.
        func release(_ id: MediaIdentifier) async {
            while true {
                if let continuation = state.withLock({ $0.parked.removeValue(forKey: id) }) {
                    continuation.resume()
                    return
                }
                await Task.yield()
            }
        }
    }

    private func gated() -> (StreamAvailability, GatedSources, AvailabilityEvents) {
        let events = AvailabilityEvents()
        let sources = GatedSources(events: events)
        let cache = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("avail-\(UUID().uuidString)"))
        let availability = StreamAvailability(sources: sources, cache: cache, observeInFlightJoin: { id, _ in
            events.joinedInFlight(id)
        })
        return (availability, sources, events)
    }

    /// Starts a check for each id and returns once all eight slots hold one.
    private func fillSlots(_ availability: StreamAvailability, _ sources: GatedSources) async -> [Task<Bool?, Never>] {
        let tasks = (1...8).map { n in Task { await availability.isAvailable(MediaIdentifier(n, .movie)) } }
        while sources.asked.count < 8 { await Task.yield() }
        return tasks
    }

    @Test("with every slot busy, parked checks get the next free slot in the order they arrived", .timeLimit(.minutes(1)))
    func test_parkedChecksAreFIFO() async {
        let (availability, sources, _) = gated()
        let running = await fillSlots(availability, sources)

        let ninth = Task { await availability.isAvailable(MediaIdentifier(9, .movie)) }
        while await availability.checkSlots.waiting < 1 { await Task.yield() }
        let tenth = Task { await availability.isAvailable(MediaIdentifier(10, .movie)) }
        while await availability.checkSlots.waiting < 2 { await Task.yield() }
        #expect(sources.asked.count == 8, "a parked check must not query while every slot is busy")

        await sources.release(MediaIdentifier(1, .movie))
        #expect(await running[0].value == true)
        while sources.asked.count < 9 { await Task.yield() }
        #expect(sources.asked.last == MediaIdentifier(9, .movie), "the first to park is the first to run")
        #expect(await availability.checkSlots.waiting == 1)

        for n in [2, 3, 4, 5, 6, 7, 8, 9, 10] { await sources.release(MediaIdentifier(n, .movie)) }
        #expect(await ninth.value == true)
        #expect(await tenth.value == true)
    }

    @Test("a cancelled parked check leaves the queue without taking a slot", .timeLimit(.minutes(1)))
    func test_cancelledCheckLeavesTheQueue() async {
        let (availability, sources, _) = gated()
        let running = await fillSlots(availability, sources)

        let parked = Task { await availability.isAvailable(MediaIdentifier(9, .movie)) }
        while await availability.checkSlots.waiting < 1 { await Task.yield() }
        parked.cancel()
        #expect(await parked.value == nil)
        #expect(await availability.checkSlots.waiting == 0)

        // Every slot comes back: eight new checks all run at once, so the cancelled one kept none.
        for n in 1...8 { await sources.release(MediaIdentifier(n, .movie)) }
        for task in running { #expect(await task.value == true) }
        let after = (11...18).map { n in Task { await availability.isAvailable(MediaIdentifier(n, .movie)) } }
        while sources.asked.count < 16 { await Task.yield() }
        #expect(!sources.asked.contains(MediaIdentifier(9, .movie)))
        for n in 11...18 { await sources.release(MediaIdentifier(n, .movie)) }
        for task in after { #expect(await task.value == true) }
    }

    @Test("concurrent duplicate callers share one source request", .timeLimit(.minutes(1)))
    func test_inFlightDedup() async throws {
        let (availability, sources, events) = gated()
        let id = MediaIdentifier(550, .movie)
        let owner = Task { await availability.isAvailable(id) }
        try await events.wait(for: .sourceRequest(id))
        let waiter = Task { await availability.isAvailable(id) }
        do {
            try await events.wait(for: .inFlightJoin(id))
        } catch {
            waiter.cancel()
            await sources.release(id)
            _ = await owner.value
            _ = await waiter.value
            throw error
        }
        await sources.release(id)

        #expect(await owner.value == true)
        #expect(await waiter.value == true)
        #expect(sources.asked == [id])
    }
}

@MainActor
@Suite("UnavailableTitlesStore — persists + 24h recheck")
struct UnavailableTitlesStoreTests {
    private func store() -> UnavailableTitlesStore {
        UnavailableTitlesStore(defaults: UserDefaults(suiteName: "unavail-\(UUID().uuidString)")!)
    }

    @Test("unavailable within 24h, stale (recheck) after")
    func test_window() {
        let store = store()
        let id = MediaIdentifier(1, .movie)
        let now = Date(timeIntervalSince1970: 1_000_000)
        store.markUnavailable(id, now: now)
        #expect(store.isUnavailable(id, now: now))
        #expect(store.isUnavailable(id, now: now.addingTimeInterval(23 * 3600)))
        #expect(!store.isUnavailable(id, now: now.addingTimeInterval(25 * 3600)))   // stale → shows again
    }

    @Test("markIfMissing keeps the original window; clear removes")
    func test_ifMissingAndClear() {
        let store = store()
        let id = MediaIdentifier(2, .movie)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        store.markUnavailable(id, now: t0)
        store.markIfMissing(id, now: t0.addingTimeInterval(3600))   // must NOT refresh the timestamp
        #expect(!store.isUnavailable(id, now: t0.addingTimeInterval(25 * 3600)))   // still expires at t0+24h
        store.clear(id)
        #expect(!store.isUnavailable(id, now: t0))
    }

    @Test("persists across instances (the restart-loses-cache regression)")
    func test_persistsAcrossInstances() {
        let defaults = UserDefaults(suiteName: "unavail-persist-\(UUID().uuidString)")!
        let id = MediaIdentifier(3, .movie)
        let first = UnavailableTitlesStore(defaults: defaults)
        first.markUnavailable(id)
        first.flush()   // what the burst's write does a moment later
        #expect(UnavailableTitlesStore(defaults: defaults).isUnavailable(id))   // reloaded fresh
    }

    @Test("a burst of marks is one write, and a record past its window is dropped on load")
    func test_burstAndPrune() {
        let defaults = UserDefaults(suiteName: "unavail-burst-\(UUID().uuidString)")!
        let writes = DefaultsWriteCounter(defaults)
        let now = Date()
        let store = UnavailableTitlesStore(defaults: defaults, now: now)
        for n in 0..<20 { store.markUnavailable(MediaIdentifier(100 + n, .movie), now: now) }
        #expect(writes.total == 0, "nothing written while the burst lasts")
        store.flush()
        #expect(writes.total == 1)

        let old = MediaIdentifier(1, .movie)
        defaults.set(["movie-1": now.addingTimeInterval(-2 * 86_400).timeIntervalSince1970,
                      "movie-2": now.timeIntervalSince1970], forKey: "den.unavailableTitles")
        let reloaded = UnavailableTitlesStore(defaults: defaults, now: now)
        #expect(!reloaded.isUnavailable(old, now: now))
        #expect((defaults.dictionary(forKey: "den.unavailableTitles") ?? [:]).keys.sorted() == ["movie-2"],
                "the stale record is gone from disk too")
    }
}

/// Counts the writes to one defaults suite.
@MainActor
final class DefaultsWriteCounter {
    private(set) var total = 0
    private var observer: (any NSObjectProtocol)?

    init(_ defaults: UserDefaults) {
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults,
                                                          queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.total += 1 }
        }
    }
}

@MainActor
@Suite("DeadStreamStore — opaque source and filename identity")
struct DeadStreamStoreTests {
    @Test("two URLs with different tokens but the same filename match")
    func test_identityByFilename() {
        let urlA = URL(string: "https://addon.example/stream/TOKEN1/Movie.mkv")!
        let urlB = URL(string: "https://addon.example/stream/TOKEN2/Movie.mkv")!
        #expect(DeadStreamStore.identity(urlA, filename: "Movie.mkv")
                == DeadStreamStore.identity(urlB, filename: "Movie.mkv"))
        #expect(DeadStreamStore.identity(urlA, filename: "Movie.mkv") == "file:movie.mkv")
    }

    @Test("falls back to the full URL when no opaque option or filename")
    func test_identityFallback() {
        let url = URL(string: "https://cdn.example/clip.mp4")!
        #expect(DeadStreamStore.identity(url) == url.absoluteString)
    }

    @Test("marked dead within TTL, live identities exclude it after expiry")
    func test_deadTTL() {
        let store = DeadStreamStore(defaults: UserDefaults(suiteName: "dead-\(UUID().uuidString)")!)
        let url = URL(string: "https://x/\(String(repeating: "a", count: 40))/0/f.mkv")!
        let content = DeadStreamStore.contentKey(MediaIdentifier(603, .movie))
        let now = Date(timeIntervalSince1970: 2_000_000)
        store.markDead(url, content: content, now: now)
        #expect(store.isDead(url, content: content, now: now))
        #expect(store.liveIdentities(now: now).contains(DeadStreamStore.deadKey(content, url)))
        #expect(!store.isDead(url, content: content, now: now.addingTimeInterval(15 * 86_400)))   // past the 14-day TTL
    }

    @Test("a dead stream is scoped to its content — a session-token identity collision can't cross titles")
    func test_deadScopedByContent() {
        let store = DeadStreamStore(defaults: UserDefaults(suiteName: "dead-\(UUID().uuidString)")!)
        // Same URL identity (a shared session token), two different titles.
        let url = URL(string: "https://addon/\(String(repeating: "b", count: 40))/f.mkv")!
        let a = DeadStreamStore.contentKey(MediaIdentifier(1, .movie))
        let b = DeadStreamStore.contentKey(MediaIdentifier(2, .movie))
        let now = Date(timeIntervalSince1970: 2_000_000)
        store.markDead(url, content: a, now: now)
        #expect(store.isDead(url, content: a, now: now))
        #expect(!store.isDead(url, content: b, now: now))   // title B unaffected
    }
}
