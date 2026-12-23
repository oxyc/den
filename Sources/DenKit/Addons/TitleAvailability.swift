import CryptoKit
import Foundation

protocol TitleAvailabilityCache: Sendable {
    func availabilityEntry(for key: String) async -> DiskCacheStore.Cached?
    func storeAvailability(_ data: Data, for key: String, ttl: TimeInterval) async
    func clearAvailability() async
}

extension DiskCacheStore: TitleAvailabilityCache {
    func availabilityEntry(for key: String) async -> Cached? { await freshEntry(for: key) }
    func storeAvailability(_ data: Data, for key: String, ttl: TimeInterval) async {
        store(data, for: key, ttl: ttl)
    }
    func clearAvailability() async { clear() }
}

/// Whether a title has a stream, for the poster fade. `.unknown` (no addons, no IMDb id, or an addon failed) must
/// never fade or hide a title — only `.unavailable` (every addon answered, zero streams) does.
public enum StreamAvailabilityState: Sendable, Equatable {
    case available, unavailable, unknown
    case unavailableFor(StreamUnavailabilityReason)

    public var unavailabilityReason: StreamUnavailabilityReason? {
        guard case .unavailableFor(let reason) = self else { return nil }
        return reason
    }

    /// The verdict a resolution gives. A data gap or a transient fault is never "unavailable": a degraded addon or
    /// one whose sources didn't all answer knows nothing about the title either way.
    public init(_ outcome: ResolveOutcome) {
        switch outcome {
        case .streams: self = .available
        case .confirmedEmpty: self = .unavailable
        case .onlyCinemaRecordings: self = .unavailableFor(.onlyCinemaRecordings)
        case .undetermined, .noIMDb, .degraded, .sourcesUnanswered, .refreshLimited: self = .unknown
        }
    }
}

/// Which episode a series poster's availability check asks about — one search per series. Den Web holds the same
/// rule in `web/src/lib/availability.svelte.ts` (`seriesAvailabilityEpisode`).
public enum SeriesAvailability {
    /// A new episode found with sources (`NewEpisodeMonitor`) wins: it is what the series offers now. Then the series'
    /// Continue Watching entry — but one still to come out is not checked at all, since "no sources" is the only
    /// answer it can give. Otherwise the first episode, once the series has started airing. nil asks nothing, so the
    /// poster is not dimmed.
    public static func episode(newEpisode: EpisodeCoord?, continuing: EpisodeCoord?, continuingIsOut: Bool,
                               firstAired: Date?, now: Date = Date(),
                               timeZone: TimeZone = .current) -> EpisodeCoord? {
        if let newEpisode { return newEpisode }
        if let continuing { return continuingIsOut ? continuing : nil }
        guard AirWindow.of(airDate: firstAired, now: now, timeZone: timeZone) == .aired else { return nil }
        return EpisodeCoord(season: 1, episode: 1)
    }

    /// The verdict's cache key: the film, or the series and the episode checked — so moving on to another episode
    /// asks again rather than keeping the last one's answer.
    public static func cacheKey(_ id: MediaIdentifier, episode: EpisodeCoord?) -> String {
        let title = "\(id.mediaType.rawValue)-\(id.id.rawValue)"
        guard id.mediaType == .tv, let episode else { return title }
        return "\(title)-s\(episode.season)e\(episode.episode)"
    }
}

/// Resolves whether a title has a playable stream, for the poster availability fade: cached (in memory and on disk)
/// and de-duplicated in flight. A **transient** answer returns nil and is NOT cached or recorded — only a confirmed
/// "no streams" fades a title, so a network blip never buries real content. A series is checked at one episode
/// (`SeriesAvailability`); without one it answers nil.
@MainActor
public final class TitleAvailability {
    /// A tiny lock-backed generation shared with captured tokens. It lets an off-main durable writer make its
    /// final rename atomically with respect to source-authority invalidation, without calling MainActor state.
    fileprivate final class AuthorityState: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0

        func replace(with generation: UInt64) { lock.withLock { self.generation = generation } }
        func isCurrent(_ expected: UInt64) -> Bool { lock.withLock { generation == expected } }
        func withCurrent<T>(_ expected: UInt64, _ body: () throws -> T) rethrows -> T? {
            try lock.withLock {
                guard generation == expected else { return nil }
                return try body()
            }
        }
    }

    /// One live check of a title — and for a series, of the episode asked about.
    public typealias Check = @Sendable (MediaIdentifier, EpisodeCoord?) async -> StreamAvailabilityState
    /// Told every title-level (film) verdict: whether it is available, and whether it was just checked (`true`) or
    /// came from a cache. A series' episode verdict only dims its poster and is not passed on.
    public typealias Record = @MainActor (MediaIdentifier, _ available: Bool, _ fresh: Bool) -> Void
    /// The exact viewer/add-on authority whose answer may be reused. It is read synchronously so a mounted poster's
    /// memo lookup stays allocation- and suspension-free; the returned value must not contain plaintext secrets.
    public typealias Authority = @MainActor @Sendable () -> String
    /// Optional diagnostic/test signal emitted only after a caller has attached to an existing live check. Keeping
    /// this observer nil in app composition roots leaves the production path synchronous and allocation-free.
    public typealias InFlightJoinObserver = @MainActor @Sendable (MediaIdentifier, EpisodeCoord?) -> Void

    /// Captured before an authoritative detail/source fetch so a late result heals only the viewer/add-on scope
    /// that performed it, even if the active profile is replaced while the fetch is suspended.
    public struct AuthorityToken: Sendable {
        /// Stable, non-secret identity for the exact viewer/add-on scope. Composition roots may retain it in
        /// operation and durable-monitor keys; the generation remains private so only this instance admits writes.
        public let identity: String
        fileprivate let value: String
        fileprivate let generation: UInt64
        fileprivate let state: AuthorityState

        /// Safe from any executor: the token carries only the lock-backed generation, never a MainActor closure.
        public var isCurrent: Bool { state.isCurrent(generation) }

        /// Runs a final durable commit atomically with respect to `invalidateAll`/authority rotation.
        public func withCurrent<T>(_ body: () throws -> T) rethrows -> T? {
            try state.withCurrent(generation, body)
        }
    }

    private struct Probe: Hashable {
        let authority: String
        let id: MediaIdentifier
        let episode: EpisodeCoord?
    }

    private struct Memo {
        let state: StreamAvailabilityState
        let expiry: Date
    }

    private let check: Check
    private let cache: any TitleAvailabilityCache
    private let record: Record?
    private let time: any TimeSource
    private let authority: Authority
    private let observeInFlightJoin: InFlightJoinObserver?
    /// The authority used by the last synchronous access. Comparing the retained digest is deliberately cheap:
    /// composition roots cache the expensive hash/Keychain inputs and only replace this value on a real change.
    private var activeAuthority: String?
    private var memo: [Probe: Memo] = [:]
    private var inFlight: [Probe: Task<StreamAvailabilityState, Never>] = [:]
    /// Incremented synchronously by `invalidateAll`; every suspended disk read/live result checks it before landing.
    private var generation: UInt64 = 0
    private let authorityState = AuthorityState()
    /// Cache clearing stays asynchronous for synchronous add-on-store callbacks, but every later read/write waits
    /// for this chain. That makes invalidation a held fence rather than a clear racing an old read or a fresh write.
    private var cacheMutation: Task<Void, Never>?
    /// Cap concurrent live addon queries so a full screen of posters checking on-appear is a trickle, not a
    /// 100-query burst (ban risk). Each check is time-bounded (addons run on the `.aggressive` fail-fast policy)
    /// and a dead addon is negatively cached, so a slot frees quickly — 8 (not 4) keeps a couple of slow
    /// first-probes from head-of-lining every other poster. A check waiting for a slot is parked in a FIFO queue
    /// and resumed when one frees, so a full screen of posters costs no wakeups while it waits; a scrolled-away
    /// poster's cancelled check leaves the queue without taking a slot.
    public let checkSlots = AsyncSemaphore(value: 8)
    /// Verdict TTLs — asymmetric because the two facts age very differently. "Has streams" is extremely
    /// sticky (a title with streams keeps them), so cache it a long time. "No streams" is the volatile one
    /// — a just-released title gains streams within hours/days — so re-check it in MINUTES so new content
    /// lights up fast; it also self-heals the instant the title is opened (`confirm`). Both are wiped on an
    /// addon-set change (`invalidateAll`).
    public static let availableTTL: TimeInterval = .days(30)
    public static let unavailableTTL: TimeInterval = .minutes(10)

    public init(cache: DiskCacheStore, record: Record? = nil,
                time: any TimeSource = SystemTimeSource(),
                authority: @escaping Authority = { "legacy" },
                observeInFlightJoin: InFlightJoinObserver? = nil,
                check: @escaping Check) {
        self.check = check
        self.cache = cache
        self.record = record
        self.time = time
        self.authority = authority
        self.observeInFlightJoin = observeInFlightJoin
    }

    init(cache: any TitleAvailabilityCache, record: Record? = nil,
         time: any TimeSource = SystemTimeSource(),
         authority: @escaping Authority = { "legacy" },
         observeInFlightJoin: InFlightJoinObserver? = nil,
         check: @escaping Check) {
        self.check = check
        self.cache = cache
        self.record = record
        self.time = time
        self.authority = authority
        self.observeInFlightJoin = observeInFlightJoin
    }

    /// Stable, non-secret identity for a viewer and the exact configured add-on capabilities. Callers may pass
    /// credential-bearing install URLs: only this SHA-256 digest reaches the memo/disk cache key.
    public static func authority(viewer: String, addons: [String]) -> String {
        let parts = [viewer] + addons.sorted()
        let canonical = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(canonical.utf8)).hexString
    }

    public func captureAuthority() -> AuthorityToken {
        let current = currentAuthority()
        return AuthorityToken(identity: current, value: current, generation: generation, state: authorityState)
    }

    /// Whether a suspended operation still belongs to this exact viewer/add-on generation.
    public func isCurrent(_ token: AuthorityToken) -> Bool {
        token.value == currentAuthority() && token.generation == generation && token.isCurrent
    }

    /// nil for a series asked about without an episode: it has no title-level streams. A film ignores `episode`.
    private static func probe(_ id: MediaIdentifier, _ episode: EpisodeCoord?, authority: String) -> Probe? {
        switch id.mediaType {
        case .movie: Probe(authority: authority, id: id, episode: nil)
        case .tv: episode.map { Probe(authority: authority, id: id, episode: $0) }
        case .person: nil
        }
    }

    /// The already-known verdict from the in-memory memo — a synchronous, fan-out-free lookup so a poster
    /// can reflect a resolved result immediately without a live probe. nil = not resolved this session
    /// (the caller falls back to a dwell-gated `isAvailable`, which reads the disk cache / re-resolves).
    public func cachedState(_ id: MediaIdentifier,
                            episode: EpisodeCoord? = nil) -> StreamAvailabilityState? {
        guard let probe = Self.probe(id, episode, authority: currentAuthority()), let cached = memo[probe]
        else { return nil }
        guard cached.expiry > time.now else {
            memo[probe] = nil
            return nil
        }
        return cached.state
    }

    public func cachedVerdict(_ id: MediaIdentifier, episode: EpisodeCoord? = nil) -> Bool? {
        cachedState(id, episode: episode).flatMap(Self.toBool)
    }

    /// The typed current verdict. A series without an episode and every transient failure remain `.unknown`.
    public func availabilityState(_ id: MediaIdentifier,
                                  episode: EpisodeCoord? = nil) async -> StreamAvailabilityState {
        await settleInvalidation()
        guard let probe = Self.probe(id, episode, authority: currentAuthority()) else { return .unknown }
        if let cached = await cachedAvailability(probe) { return cached }
        let expectedGeneration = generation
        guard probe.authority == currentAuthority(), expectedGeneration == generation else { return .unknown }
        if let task = inFlight[probe] {
            observeInFlightJoin?(probe.id, probe.episode)
            let outcome = await task.value
            guard !task.isCancelled, expectedGeneration == generation,
                  probe.authority == currentAuthority() else { return .unknown }
            return outcome   // dedup; owner caches
        }
        do { try await checkSlots.acquire() } catch { return .unknown }   // cancelled while parked: no slot was taken
        guard expectedGeneration == generation, probe.authority == currentAuthority() else {
            await checkSlots.release()
            return .unknown
        }
        let result = await live(probe)
        await checkSlots.release()
        return result
    }

    /// nil = unknown (a series without an episode, or a transient failure) → no fade applied.
    public func isAvailable(_ id: MediaIdentifier, episode: EpisodeCoord? = nil) async -> Bool? {
        Self.toBool(await availabilityState(id, episode: episode))
    }

    /// An answer already on hand: this session's memo, then the disk cache. Nil means it still has to be fetched.
    private func cachedAvailability(_ probe: Probe) async -> StreamAvailabilityState? {
        if let cached = memo[probe] {
            if cached.expiry > time.now {
                note(probe, state: cached.state, fresh: false)
                return cached.state
            }
            memo[probe] = nil
        }
        let expectedGeneration = generation
        guard let entry = await cache.availabilityEntry(for: Self.key(probe)), expectedGeneration == generation
        else { return nil }
        guard probe.authority == currentAuthority() else { return nil }
        if let current = memo[probe], current.expiry > time.now {
            note(probe, state: current.state, fresh: false)
            return current.state
        }
        let state: StreamAvailabilityState = entry.data == Data("1".utf8)
            ? .available
            : (entry.data == Data("c".utf8) ? .unavailableFor(.onlyCinemaRecordings) : .unavailable)
        setMemo(probe, state, expiry: entry.expiry)
        note(probe, state: state, fresh: false)
        return state
    }

    /// One live check, run while holding a slot.
    private func live(_ probe: Probe) async -> StreamAvailabilityState {
        // Re-check after the wait: a peer requesting the same probe may have become the in-flight owner while
        // we were parked for a slot (the miss-check above raced the wait), so we don't both fan out.
        guard probe.authority == currentAuthority() else { return .unknown }
        if let task = inFlight[probe] {
            let expectedGeneration = generation
            observeInFlightJoin?(probe.id, probe.episode)
            let outcome = await task.value
            guard !task.isCancelled, expectedGeneration == generation,
                  probe.authority == currentAuthority() else { return .unknown }
            return outcome
        }
        let expectedGeneration = generation
        let task = Task<StreamAvailabilityState, Never> { [check] in await check(probe.id, probe.episode) }
        inFlight[probe] = task
        let outcome = await task.value
        // Bail if `invalidateAll` (addon-set change) replaced/cleared our slot while we were parked on the
        // fetch: this outcome was computed against a since-changed addon set, so DON'T persist it (a 30-day
        // disk write) or record it. The inner Task is non-throwing, so cancel doesn't unwind us here.
        guard inFlight[probe] == task, expectedGeneration == generation,
              probe.authority == currentAuthority() else { return .unknown }
        inFlight[probe] = nil
        guard Self.toBool(outcome) != nil else { return .unknown }   // transient — never cache or record
        setMemo(probe, outcome)
        guard await persist(Self.payload(outcome), for: Self.key(probe), ttl: Self.ttl(outcome),
                            authority: probe.authority, generation: expectedGeneration) else { return .unknown }
        note(probe, state: outcome, fresh: true)
        return outcome
    }

    /// In-memory accelerator over the authoritative disk cache; bounded so it can't grow
    /// without limit on a long browse (cleared wholesale — the disk cache repopulates it).
    private func setMemo(_ probe: Probe, _ state: StreamAvailabilityState, expiry: Date? = nil) {
        if memo.count >= 2000 { memo.removeAll(keepingCapacity: true) }
        memo[probe] = Memo(state: state, expiry: expiry ?? time.now.addingTimeInterval(Self.ttl(state)))
    }

    private func note(_ probe: Probe, state: StreamAvailabilityState, fresh: Bool) {
        guard probe.episode == nil else { return }
        guard let available = Self.toBool(state) else { return }
        record?(probe.id, available, fresh)
    }

    /// Wipe all cached availability. Call when the addon set changes — authority keys prevent cross-set reuse,
    /// while this eager invalidation drops the old set's memory, disk and running work immediately.
    public func invalidateAll() {
        activeAuthority = authority()
        generation &+= 1
        authorityState.replace(with: generation)
        memo.removeAll(keepingCapacity: true)
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
        let cache = cache, prior = cacheMutation
        prior?.cancel()
        cacheMutation = Task {
            await prior?.value
            await cache.clearAvailability()
        }
    }

    /// Retire memory and running work for a viewer/profile replacement without clearing the authority-keyed disk
    /// directory. The replacement viewer can therefore read its own exact entry immediately, while every caller
    /// suspended under the previous generation lands as unknown.
    public func rotateAuthority() {
        let replacement = authority()
        guard activeAuthority != replacement else { return }
        rotate(to: replacement)
    }

    private func currentAuthority() -> String {
        let current = authority()
        if let activeAuthority, activeAuthority != current {
            rotate(to: current)
        } else {
            activeAuthority = current
        }
        return current
    }

    private func rotate(to replacement: String) {
        activeAuthority = replacement
        generation &+= 1
        authorityState.replace(with: generation)
        memo.removeAll(keepingCapacity: true)
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
        cacheMutation?.cancel()
    }

    private func settleInvalidation() async {
        while true {
            let expectedGeneration = generation
            await cacheMutation?.value
            if expectedGeneration == generation { return }
        }
    }

    /// Heal the cache from an AUTHORITATIVE stream fetch (the details / episode list / Sources screen). Proving a
    /// title (or the series' checked episode) has streams clears a stale "unavailable"; a confirmed-empty marks it.
    /// This is why opening a title that plays un-dims it without waiting for the re-check.
    public func confirm(_ id: MediaIdentifier, episode: EpisodeCoord? = nil, available: Bool,
                        authority token: AuthorityToken? = nil) {
        confirm(id, episode: episode, state: available ? .available : .unavailable, authority: token)
    }

    /// Heal with the same typed result as a direct source fetch. Only final available/unavailable outcomes persist;
    /// a transient `.unknown` can never erase the last authoritative verdict.
    public func confirm(_ id: MediaIdentifier, episode: EpisodeCoord? = nil, state: StreamAvailabilityState,
                        authority token: AuthorityToken? = nil) {
        guard Self.toBool(state) != nil else { return }
        let current = currentAuthority()
        if let token {
            guard token.value == current, token.generation == generation else { return }
        }
        guard let probe = Self.probe(id, episode, authority: current) else { return }
        inFlight.removeValue(forKey: probe)?.cancel()
        setMemo(probe, state)
        note(probe, state: state, fresh: true)
        let key = Self.key(probe)
        let payload = Self.payload(state)
        let ttl = Self.ttl(state)
        let expectedGeneration = generation
        Task {
            _ = await self.persist(payload, for: key, ttl: ttl, authority: current,
                                   generation: expectedGeneration)
        }
    }

    private func persist(_ payload: Data, for key: String, ttl: TimeInterval, authority expectedAuthority: String,
                         generation expected: UInt64) async -> Bool {
        guard expected == generation, expectedAuthority == currentAuthority() else { return false }
        let cache = cache, prior = cacheMutation
        let mutation = Task { @MainActor [weak self] in
            await prior?.value
            guard let self, expected == self.generation,
                  expectedAuthority == self.currentAuthority() else { return }
            await cache.storeAvailability(payload, for: key, ttl: ttl)
        }
        cacheMutation = mutation
        await mutation.value
        return expected == generation && expectedAuthority == currentAuthority()
    }

    private static func key(_ probe: Probe) -> String {
        "v2:\(probe.authority):\(SeriesAvailability.cacheKey(probe.id, episode: probe.episode))"
    }
    private static func payload(_ state: StreamAvailabilityState) -> Data {
        if state.unavailabilityReason == .onlyCinemaRecordings { return Data("c".utf8) }
        return Data((Self.toBool(state) == true ? "1" : "0").utf8)
    }
    private static func ttl(_ state: StreamAvailabilityState) -> TimeInterval {
        Self.toBool(state) == true ? availableTTL : unavailableTTL
    }

    private static func toBool(_ state: StreamAvailabilityState) -> Bool? {
        switch state {
        case .available: true
        case .unavailable, .unavailableFor: false
        case .unknown: nil
        }
    }
}
