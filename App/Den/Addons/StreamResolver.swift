import DenKit
import Foundation
// The authority bridge, coalescer and cancellation primitives stay together so their lifecycle is reviewable.
// swiftlint:disable file_length

/// The viewer inputs that can change stream ordering. Keeping both identity and language in the key prevents a
/// resolve warmed by one profile from crossing into another, even when the two happen to prefer the same language.
struct StreamResolutionScope: Hashable, Sendable {
    let profileID: String
    let preferredAudioLanguage: String?
    var interfaceLocale = InterfaceLanguage.english.localeIdentifier
    /// The list is for a viewer, who may be answered early (`AddonClient.streamsResult(earlyAnswer:)`). In the key
    /// so an early list is never handed to a caller that waits for every source.
    var earlyAnswer = false

    static let legacy = Self(profileID: "legacy", preferredAudioLanguage: nil)

    func answeringEarly(_ early: Bool) -> Self {
        var scope = self
        scope.earlyAnswer = early
        return scope
    }

    var cacheWarmScope: String { "\(profileID)\u{1f}\(preferredAudioLanguage ?? "-")" }
}

/// One activation of a stream scope. The semantic scope remains the settled-cache key; `generation` owns only
/// live work, so a persistent profile can deliberately reuse a warm settled answer after switching back while an
/// A -> B -> A flight from the first activation can never join or publish into the second.
struct StreamResolutionAuthority: Hashable, Sendable {
    let scope: StreamResolutionScope
    let generation: UInt64

    static let legacy = Self(scope: .legacy, generation: 0)
}

struct StreamScopeRetirement: Sendable {
    let authority: StreamResolutionAuthority
    let purgeSettled: Bool
}

/// A small main-actor bridge from the profile coordinator to off-actor source resolution. It holds the active
/// preference object, not a launch-time language snapshot, so changing the setting also changes the next cache key.
@MainActor
final class ActiveStreamProfile {
    private struct CachedAvailabilityAuthority {
        let scope: StreamResolutionScope
        let addons: [URL]
        let digest: String
    }

    private var identity: ProfileIdentity
    private var preferences: UserPreferences
    private var mode: ProfileMode
    private var generation: UInt64 = 0
    private var retirementHandler: (@Sendable (StreamScopeRetirement) -> Void)?
    private weak var observedAudioPreferences: UserPreferences?
    private var audioObserverID: UUID?
    private let cacheWarmOwner: AddonStreamCacheWarmOwner
    private var cachedAvailabilityAuthority: CachedAvailabilityAuthority?

    init(identity: ProfileIdentity, preferences: UserPreferences, mode: ProfileMode = .owner,
         cacheWarmOwner: AddonStreamCacheWarmOwner? = nil) {
        self.identity = identity
        self.preferences = preferences
        self.mode = mode
        self.cacheWarmOwner = cacheWarmOwner ?? AddonStreamCacheWarmOwner(scope: "inactive")
        self.cacheWarmOwner.activate(scope.cacheWarmScope)
        observeAudioLanguage(on: preferences)
    }

    func activate(_ profile: ProfileSession) {
        guard identity != profile.identity || preferences !== profile.preferences else { return }
        retireCurrent(purgeSettled: mode == .visitor)
        identity = profile.identity
        preferences = profile.preferences
        mode = profile.mode
        observeAudioLanguage(on: profile.preferences)
        cacheWarmOwner.activate(scope.cacheWarmScope)
        cachedAvailabilityAuthority = nil
    }

    func onRetirement(_ handler: @escaping @Sendable (StreamScopeRetirement) -> Void) {
        retirementHandler = handler
    }

    func purge(_ retiredIdentity: ProfileIdentity) {
        if identity == retiredIdentity {
            retireCurrent(purgeSettled: true)
        } else {
            retirementHandler?(StreamScopeRetirement(
                authority: StreamResolutionAuthority(
                    scope: StreamResolutionScope(profileID: retiredIdentity.rawValue,
                                                  preferredAudioLanguage: nil),
                    generation: generation),
                purgeSettled: true
            ))
        }
    }

    var authority: StreamResolutionAuthority { .init(scope: scope, generation: generation) }

    private func retireCurrent(purgeSettled: Bool) {
        let retired = authority
        generation &+= 1
        retirementHandler?(StreamScopeRetirement(authority: retired, purgeSettled: purgeSettled))
    }

    private func observeAudioLanguage(on observed: UserPreferences) {
        if let audioObserverID {
            observedAudioPreferences?.removePreferredAudioLanguageObserver(audioObserverID)
        }
        observedAudioPreferences = observed
        audioObserverID = observed.observePreferredAudioLanguage { [weak self, weak observed] retiredLanguage in
            guard let self, let observed, self.preferences === observed else { return }
            let retired = StreamResolutionAuthority(
                scope: StreamResolutionScope(profileID: self.identity.rawValue,
                                              preferredAudioLanguage: retiredLanguage),
                generation: self.generation)
            self.generation &+= 1
            self.retirementHandler?(StreamScopeRetirement(authority: retired, purgeSettled: false))
            self.cacheWarmOwner.activate(self.scope.cacheWarmScope)
            self.cachedAvailabilityAuthority = nil
        }
    }

    var scope: StreamResolutionScope {
        StreamResolutionScope(profileID: identity.rawValue,
                              preferredAudioLanguage: preferences.preferredAudioLanguage,
                              interfaceLocale: preferences.interfaceLanguage.localeIdentifier)
    }

    /// The synchronous poster hot path asks for this on every memo lookup. Hash only when the viewer inputs or
    /// exact credential-bearing add-on list changes; ordinary mounted-poster reads return the retained digest.
    func availabilityAuthority(addons: [URL]) -> String {
        let scope = scope
        if let cached = cachedAvailabilityAuthority, cached.scope == scope, cached.addons == addons {
            return cached.digest
        }
        let digest = TitleAvailability.authority(
            viewer: "\(scope.profileID):\(scope.preferredAudioLanguage ?? "-"):\(scope.interfaceLocale)",
            addons: addons.map(\.absoluteString)
        )
        cachedAvailabilityAuthority = CachedAvailabilityAuthority(scope: scope, addons: addons, digest: digest)
        return digest
    }
}

/// A provider that can resolve against the exact profile inputs captured in the coalescer's cache key. The fallback
/// `SourcesProviding` path remains for mocks and non-profile-aware providers.
protocol ProfileScopedSourcesProviding: SourcesProviding {
    func resolveSources(for id: MediaIdentifier, scope: StreamResolutionScope) async -> SourcesResolution
    func resolveSources(for id: MediaIdentifier, season: Int, episode: Int,
                        scope: StreamResolutionScope) async -> SourcesResolution
    func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?,
                        scope: StreamResolutionScope) async -> SourcesResolution
    func resolveCinemaRecordings(for id: MediaIdentifier, season: Int?, episode: Int?,
                                 scope: StreamResolutionScope) async -> SourcesResolution
}

extension ProfileScopedSourcesProviding {
    func resolveCinemaRecordings(for id: MediaIdentifier, season: Int?, episode: Int?,
                                 scope: StreamResolutionScope) async -> SourcesResolution {
        await resolveCinemaRecordings(for: id, season: season, episode: episode)
    }
    /// Default: a provider that keeps no cache of its own just resolves again for the scope.
    func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?,
                        scope: StreamResolutionScope) async -> SourcesResolution {
        if let season { return await resolveSources(for: id, season: season, episode: episode ?? 0, scope: scope) }
        return await resolveSources(for: id, scope: scope)
    }
}

/// Coalesces stream resolution across the app so a title's `/stream` fan-out (across every stream addon)
/// isn't re-run 2–3× on the browse → open → play funnel. Wraps the raw `AddonSourcesProvider` with:
///  - **in-flight dedupe** — concurrent callers for the same `(id, season, episode)` share one fan-out;
///  - a **short in-memory TTL** — a just-resolved title is reused briefly, so the availability probe that
///    dims a poster ALSO warms the streams the Detail / Sources / Play / Binge screens then ask for
///    (pressing Play on a title you just browsed is instant, and addon request volume ~halves).
///
/// The cache is **in-memory only and short**: stream URLs are dynamic / `no-store` (signed, time-limited),
/// so they must never be persisted — this is a session coalescer, NOT an HTTP cache (the cacheable APIs
/// honour their own `Cache-Control` headers via `CachingHTTPClient`; streams deliberately don't). Only
/// settled outcomes (`.streams` / `.noSources`) are cached; a transient (`.unreachable` / `.notOnIMDb` /
/// `.noStreamAddons`) always re-resolves so a blip can't pin "no sources".
actor StreamResolver: SourcesProviding {
    private let inner: any SourcesProviding
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private let resolutionAuthority: @Sendable () async -> StreamResolutionAuthority
    private let sourceAuthority: @Sendable () async -> String
    private let cacheWarmOwner: AddonStreamCacheWarmOwner?

    private struct CacheKey: Hashable {
        let id: MediaIdentifier
        let season: Int?
        let episode: Int?
        let scope: StreamResolutionScope
        /// Exact viewer/add-on membership. A same-profile add-on replacement must never reuse the old list.
        let sourceAuthority: String
    }
    private struct Key: Hashable {
        let cache: CacheKey
        let generation: UInt64
        /// Actor-owned add-on epoch captured before the authority closures yield. `invalidateAll` advances it, so a
        /// key that resumes after invalidation cannot install a flight after the invalidation sweep has finished.
        let sourceRevision: UInt64
    }
    private struct Entry { let resolution: SourcesResolution; let expiry: Date }
    private var cache: [CacheKey: Entry] = [:]
    private var inFlight: [Key: Flight] = [:]
    private var recheckFlight: [Key: Task<SourcesResolution, Never>] = [:]
    /// Highest retired activation for each profile. Unlike a one-shot dictionary sweep, this remains as an admission
    /// fence for keys that captured their authority before retirement but resume on this actor afterwards.
    private var retiredGeneration: [String: UInt64] = [:]
    private var sourceRevision: UInt64 = 0

    init(inner: any SourcesProviding, ttl: TimeInterval = 90,
         now: @escaping @Sendable () -> Date = Date.init,
         resolutionScope: @escaping @Sendable () async -> StreamResolutionScope = { .legacy },
         resolutionAuthority: (@Sendable () async -> StreamResolutionAuthority)? = nil,
         sourceAuthority: @escaping @Sendable () async -> String = { "legacy" },
         cacheWarmOwner: AddonStreamCacheWarmOwner? = nil) {
        self.inner = inner
        self.ttl = ttl
        self.now = now
        self.resolutionAuthority = resolutionAuthority ?? {
            StreamResolutionAuthority(scope: await resolutionScope(), generation: 0)
        }
        self.sourceAuthority = sourceAuthority
        self.cacheWarmOwner = cacheWarmOwner
    }

    func sources(for id: MediaIdentifier) async -> [RankedStream] {
        if case .streams(let s, _) = await resolveSources(for: id) { return s }
        return []
    }

    func sources(for id: MediaIdentifier, season: Int, episode: Int) async -> [RankedStream] {
        if case .streams(let s, _) = await resolveSources(for: id, season: season, episode: episode) { return s }
        return []
    }

    func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
        await coalesced(await key(id: id, season: nil, episode: nil, earlyAnswer: true))
    }

    func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
        await coalesced(await key(id: id, season: season, episode: episode, earlyAnswer: true))
    }

    /// A list a decision rests on: its own cache entry and fan-out, never one a viewer's early list filled.
    func resolveSourcesWaitingForAll(for id: MediaIdentifier, season: Int?, episode: Int?) async
        -> SourcesResolution {
        await coalesced(await key(id: id, season: season, episode: season == nil ? nil : episode,
                                  earlyAnswer: false))
    }

    func resolveCinemaRecordings(for id: MediaIdentifier, season: Int?, episode: Int?) async
        -> SourcesResolution {
        let authority = await resolutionAuthority()
        let result = if let scoped = inner as? any ProfileScopedSourcesProviding {
            await scoped.resolveCinemaRecordings(for: id, season: season, episode: episode,
                                                 scope: authority.scope)
        } else {
            await inner.resolveCinemaRecordings(for: id, season: season, episode: episode)
        }
        return await resolutionAuthority() == authority ? result : .cancelled
    }

    func availability(for id: MediaIdentifier) async -> StreamAvailabilityState {
        Self.availability(await resolveSources(for: id))
    }

    func availability(for id: MediaIdentifier, season: Int, episode: Int) async -> StreamAvailabilityState {
        Self.availability(await resolveSources(for: id, season: season, episode: episode))
    }

    /// The availability probe shares the SAME resolve — so dimming a poster warms the streams the title (or the
    /// series' episode) then plays.
    private static func availability(_ resolution: SourcesResolution) -> StreamAvailabilityState {
        switch resolution {
        case .streams: return .available
        case .noSources, .onlyCinemaRecordings: return .unavailable
        case .notOnIMDb, .unreachable, .cancelled, .noStreamAddons, .degraded, .sourcesUnanswered,
             .refreshLimited, .updateRequired:
            return .unknown
        }
    }

    /// Ask again past this cache, any fan-out already in flight (which may be answered from the caches being
    /// skipped), the device's HTTP copy and the addon's own. The answer becomes the cached one when settled; an
    /// unsettled one drops the old entry, so the next ask resolves rather than replaying what was re-checked. A
    /// refused rebuild is the exception: it retains the exact prior entry because no new verdict was admitted.
    func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution {
        // The viewer's key: what is re-checked is what the Sources screen reads next. den-scout waits for every
        // source on a `fresh=1` list whatever the header says.
        let key = await key(id: id, season: season, episode: season == nil ? nil : episode, earlyAnswer: true)
        guard admits(key) else { return .cancelled }
        if let task = recheckFlight[key] {
            let result = await task.value
            let currentAuthority = await sourceAuthority()
            let currentResolutionAuthority = await resolutionAuthority()
            guard recheckFlight[key] == task,
                  admits(key),
                  key.cache.sourceAuthority == currentAuthority,
                  Self.matches(key, currentResolutionAuthority) else {
                return .cancelled
            }
            return result
        }
        let retained = cache[key.cache]
        // A plain fan-out still running must not land its older answer over this one (`coalesced` writes the
        // cache only while it still owns the slot).
        inFlight[key] = nil
        let inner = self.inner
        let task = Task<SourcesResolution, Never> {
            if let scoped = inner as? any ProfileScopedSourcesProviding {
                return await scoped.recheckSources(
                    for: id, season: key.cache.season, episode: key.cache.episode, scope: key.cache.scope
                )
            }
            return await inner.recheckSources(for: id, season: key.cache.season, episode: key.cache.episode)
        }
        recheckFlight[key] = task
        let result = await task.value
        let currentAuthority = await sourceAuthority()
        let currentResolutionAuthority = await resolutionAuthority()
        // `invalidateAll` owns this standalone fresh flight too. A transport may ignore cancellation, so slot
        // ownership and exact add-on authority — not cancellation alone — decide whether its result can land.
        guard recheckFlight[key] == task,
              admits(key),
              key.cache.sourceAuthority == currentAuthority,
              Self.matches(key, currentResolutionAuthority) else {
            if recheckFlight[key] == task { recheckFlight[key] = nil }
            return .cancelled
        }
        recheckFlight[key] = nil
        if case .refreshLimited = result {
            cache[key.cache] = retained
        } else {
            cache[key.cache] = Self.cacheable(result)
                ? Entry(resolution: result, expiry: now().addingTimeInterval(ttl)) : nil
        }
        return result
    }

    /// Drop the coalescing cache when the addon set changes. Profile identity and language are part of each key,
    /// but addon membership is process-wide and deliberately invalidates every profile's prior answer.
    func invalidateAll() {
        sourceRevision &+= 1
        cache.removeAll()
        inFlight.values.forEach { $0.retire() }
        inFlight.removeAll()
        recheckFlight.values.forEach { $0.cancel() }
        recheckFlight.removeAll()
        cacheWarmOwner?.cancel()
    }

    /// Retire exactly one activation. Settled results survive ordinary persistent-profile switches, but Visitor
    /// disposal and authenticated profile deletion purge every language/source variant for that identity.
    func retire(_ retirement: StreamScopeRetirement) {
        let profileID = retirement.authority.scope.profileID
        let generation = retirement.authority.generation
        retiredGeneration[profileID] = max(retiredGeneration[profileID] ?? generation, generation)
        let flights = inFlight.filter {
            $0.key.cache.scope.profileID == profileID
                && (retirement.purgeSettled || $0.key.generation <= generation)
        }
        for (key, flight) in flights {
            flight.retire()
            inFlight[key] = nil
        }
        let rechecks = recheckFlight.filter {
            $0.key.cache.scope.profileID == profileID
                && (retirement.purgeSettled || $0.key.generation <= generation)
        }
        for (key, task) in rechecks {
            task.cancel()
            recheckFlight[key] = nil
        }
        if retirement.purgeSettled {
            cache = cache.filter { $0.key.scope.profileID != profileID }
        }
    }

    private func key(id: MediaIdentifier, season: Int?, episode: Int?, earlyAnswer: Bool) async -> Key {
        // Capture before either authority closure yields. If add-ons invalidate while they are suspended, the key is
        // rejected by `admits` instead of creating work after `invalidateAll` has already swept the dictionaries.
        let sourceRevision = self.sourceRevision
        async let resolution = resolutionAuthority()
        async let source = sourceAuthority()
        let (resolvedAuthority, resolvedSource) = await (resolution, source)
        let scope = resolvedAuthority.scope.answeringEarly(earlyAnswer)
        return Key(cache: CacheKey(id: id, season: season, episode: episode, scope: scope,
                                   sourceAuthority: resolvedSource), generation: resolvedAuthority.generation,
                   sourceRevision: sourceRevision)
    }

    private func coalesced(_ key: Key) async -> SourcesResolution {
        guard admits(key) else { return .cancelled }
        if let entry = cache[key.cache], entry.expiry > now() { return entry.resolution }
        // Join a fan-out still wanted by someone; one every caller has walked away from is being aborted.
        if let flight = inFlight[key], flight.join() { return await Self.wait(for: flight) }
        let inner = self.inner
        let task = Task<SourcesResolution, Never> {
            // The scope carries `earlyAnswer`, so a scoped provider asks early exactly for a viewer's key.
            if let scoped = inner as? any ProfileScopedSourcesProviding {
                if let season = key.cache.season {
                    return await scoped.resolveSources(for: key.cache.id, season: season,
                                                       episode: key.cache.episode ?? 0, scope: key.cache.scope)
                }
                return await scoped.resolveSources(for: key.cache.id, scope: key.cache.scope)
            }
            if !key.cache.scope.earlyAnswer {
                return await inner.resolveSourcesWaitingForAll(
                    for: key.cache.id, season: key.cache.season, episode: key.cache.episode)
            }
            if let season = key.cache.season {
                return await inner.resolveSources(for: key.cache.id, season: season,
                                                  episode: key.cache.episode ?? 0)
            }
            return await inner.resolveSources(for: key.cache.id)
        }
        let flight = Flight(task)
        _ = flight.join()
        inFlight[key] = flight
        // The flight settles its slot when its fan-out ends, not when its creator stops waiting: a creator that
        // walks away (Back, a deadline) while a poster still waits must not drop the answer that poster gets.
        Task { [self] in await settle(key, flight: flight, result: await task.value) }
        let result = await Self.wait(for: flight)
        // Still waiting to the end, the creator holds the real answer: settle now, so the next ask sees the cache.
        if !Task.isCancelled { settle(key, flight: flight, result: result) }
        return result
    }

    /// Callers waiting on the title's fan-outs in flight: how a test knows a second caller has joined one.
    func waiting(for id: MediaIdentifier) -> Int {
        inFlight.filter { $0.key.cache.id == id }.values.map(\.waiting).reduce(0, +)
    }

    /// Clear a finished flight's slot and keep its answer. Idempotent, so the creator and the flight's own
    /// completion can both call it.
    private func settle(_ key: Key, flight: Flight, result: SourcesResolution) {
        // If `invalidateAll` ran (or a newer creator replaced the slot) while the fetch ran, this result was
        // computed against a since-changed addon set — don't re-populate the cache or clobber the newer flight.
        guard admits(key), inFlight[key] === flight else { return }
        inFlight[key] = nil
        // A cancelled fan-out's answer is whatever happened to land before the abort: never the title's answer.
        if Self.cacheable(result), !flight.task.isCancelled {
            cache[key.cache] = Entry(resolution: result, expiry: now().addingTimeInterval(ttl))
        }
    }

    private func admits(_ key: Key) -> Bool {
        guard key.sourceRevision == sourceRevision else { return false }
        guard let retired = retiredGeneration[key.cache.scope.profileID] else { return true }
        return key.generation > retired
    }

    private static func matches(_ key: Key, _ authority: StreamResolutionAuthority) -> Bool {
        key.generation == authority.generation
            && key.cache.scope == authority.scope.answeringEarly(key.cache.scope.earlyAnswer)
    }

    /// One shared fan-out and the callers still waiting on it. Counted under a lock rather than on the actor, so
    /// a caller's cancellation lets go synchronously: by the time a Retry asks, the fan-out it replaces is
    /// already abandoned and being aborted, and the Retry starts its own.
    private final class Flight: @unchecked Sendable {
        let task: Task<SourcesResolution, Never>
        private let lock = NSLock()
        private var waiters = 0
        private var abandoned = false
        private var answers: [ObjectIdentifier: FirstAnswer] = [:]

        init(_ task: Task<SourcesResolution, Never>) { self.task = task }

        var waiting: Int { lock.withLock { waiters } }

        /// False once every caller has left: the fan-out is being cancelled, and must not be joined.
        func join() -> Bool {
            lock.withLock {
                guard !abandoned else { return false }
                waiters += 1
                return true
            }
        }

        func leave(cancelled: Bool) {
            let abort: Bool = lock.withLock {
                waiters -= 1
                guard waiters == 0, cancelled else { return false }
                abandoned = true
                return true
            }
            if abort { task.cancel() }
        }

        func retire() {
            let waiting: [FirstAnswer]? = lock.withLock {
                guard !abandoned else { return nil }
                abandoned = true
                waiters = 0
                defer { answers.removeAll() }
                return Array(answers.values)
            }
            guard let waiting else { return }
            task.cancel()
            waiting.forEach { _ = $0.give(.cancelled) }
        }

        /// Install the cancellation race after joining. Retirement can land between those two operations, so an
        /// already-retired flight answers immediately rather than leaving that waiter behind on ignored cancellation.
        func attach(_ answer: FirstAnswer) -> Bool {
            let active = lock.withLock {
                guard !abandoned else { return false }
                answers[ObjectIdentifier(answer)] = answer
                return true
            }
            if !active { _ = answer.give(.cancelled) }
            return active
        }
    }

    /// Await a shared fan-out. A caller that stops waiting (the Sources screen's deadline, its Retry, Back) is
    /// answered at once with non-visible `.cancelled`, which nothing caches; when every caller has stopped, it is
    /// cancelled, so its requests are aborted rather than left running unowned. One caller leaving never aborts
    /// it for another still waiting.
    private static func wait(for flight: Flight) async -> SourcesResolution {
        let answer = FirstAnswer()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                if flight.attach(answer) {
                    Task {
                        let result = await flight.task.value
                        if answer.give(result) { flight.leave(cancelled: false) }
                    }
                }
            }
        } onCancel: {
            if answer.give(.cancelled) { flight.leave(cancelled: true) }
        }
    }

    /// Resumes a waiter once, with whichever comes first: the fan-out's answer or the waiter's cancellation.
    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<SourcesResolution, Never>?
        private var given: SourcesResolution?

        func wait(_ waiting: CheckedContinuation<SourcesResolution, Never>) {
            let ready: SourcesResolution? = lock.withLock {
                if let given { return given }
                continuation = waiting
                return nil
            }
            if let ready { waiting.resume(returning: ready) }
        }

        /// True for the first answer only.
        func give(_ result: SourcesResolution) -> Bool {
            let (first, waiting): (Bool, CheckedContinuation<SourcesResolution, Never>?) = lock.withLock {
                guard given == nil else { return (false, nil) }
                given = result
                defer { continuation = nil }
                return (true, continuation)
            }
            waiting?.resume(returning: result)
            return first
        }
    }

    /// Cache only SETTLED outcomes — a transient fault / config gap must re-resolve, never stick.
    private static func cacheable(_ resolution: SourcesResolution) -> Bool {
        switch resolution {
        case .streams, .noSources, .onlyCinemaRecordings: return true
        // A degraded answer is transient by definition — caching it would outlast the outage.
        case .notOnIMDb, .unreachable, .cancelled, .noStreamAddons, .degraded, .sourcesUnanswered,
             .refreshLimited, .updateRequired:
            return false
        }
    }
}
