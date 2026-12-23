import Foundation

/// What resolving a title's trailer found: the answer, plus the YouTube id a surface hands off to when none of an
/// `.inline` answer's candidates plays on this device.
public struct TrailerAnswer: Sendable, Equatable {
    public let trailer: ResolvedTrailer
    /// Only set beside `.inline`: the add-on's own YouTube id, else the TMDB key. nil when there is none.
    public let youtubeFallback: String?

    public init(_ trailer: ResolvedTrailer, youtubeFallback: String? = nil) {
        self.trailer = trailer
        self.youtubeFallback = youtubeFallback
    }
}

/// The seam a client resolves trailers through.
public protocol TrailerProviding: Sendable {
    func resolve(_ id: MediaIdentifier, tmdbKey: String?) async -> ResolvedTrailer
    /// The resolved surface plus the external handoff retained behind inline candidate failure. Providers without
    /// an alternate keep their existing `resolve` implementation through the default below.
    func answer(_ id: MediaIdentifier, tmdbKey: String?) async -> TrailerAnswer
    /// Drop any remembered answer for `id`, so the next `resolve` asks again — a retry must not replay a
    /// capability that may have expired.
    func forget(_ id: MediaIdentifier) async
}

extension TrailerProviding {
    public func answer(_ id: MediaIdentifier, tmdbKey: String?) async -> TrailerAnswer {
        TrailerAnswer(await resolve(id, tmdbKey: tmdbKey))
    }

    public func forget(_ id: MediaIdentifier) async {}
}

/// The one trailer resolver every client asks (tvOS and iOS/iPadOS): in-flight dedupe, a success cache, a shorter
/// failure cache, and the TMDB `/videos` floor.
///
/// - Concurrent asks for the same (title, TMDB key) share one fan-out over the meta add-ons.
/// - A trailer does not change minute to minute, so an answer is remembered for ten minutes; "no trailer" for two,
///   since it is usually a service that was momentarily down and a sticky miss is worse than a retry.
/// - `.unreachable` (discovery did not finish) is never remembered, so a retry asks again.
/// - With no TMDB key in hand, the floor key is looked up beside the add-on lookup and used when the add-ons
///   produced nothing playable. It is keyed by the (title, key) pair so a YouTube answer that depends on the key is
///   not served to a caller that passed another.
public actor TrailerCache: TrailerProviding {
    /// Resolve through the add-ons. Must answer `.unreachable` when it could not ask them (no approval, no network).
    public typealias Lookup = @Sendable (MediaIdentifier, String?) async -> TrailerAnswer
    /// The title's TMDB trailer key; throws when TMDB could not be asked.
    public typealias FloorKey = @Sendable (MediaIdentifier) async throws -> String?

    private struct Key: Hashable {
        let id: MediaIdentifier
        let tmdbKey: String?
    }

    static let ttl: TimeInterval = 600
    static let failureTTL: TimeInterval = 120

    private let lookup: Lookup
    private let floorKey: FloorKey?
    private let now: @Sendable () -> Date
    private var inFlight: [Key: Task<TrailerAnswer, Never>] = [:]
    private var cached: [Key: (answer: TrailerAnswer, at: Date)] = [:]

    public init(lookup: @escaping Lookup, floorKey: FloorKey? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.lookup = lookup
        self.floorKey = floorKey
        self.now = now
    }

    public func resolve(_ id: MediaIdentifier, tmdbKey: String?) async -> ResolvedTrailer {
        await answer(id, tmdbKey: tmdbKey).trailer
    }

    public func answer(_ id: MediaIdentifier, tmdbKey: String?) async -> TrailerAnswer {
        let key = Key(id: id, tmdbKey: tmdbKey)
        if let hit = cached[key], now().timeIntervalSince(hit.at) < Self.ttl(for: hit.answer.trailer) {
            return hit.answer
        }
        if let inflight = inFlight[key] { return await inflight.value }
        let task = Task { [lookup, floorKey] in
            await Self.discover(id, tmdbKey: tmdbKey, lookup: lookup, floorKey: floorKey)
        }
        inFlight[key] = task
        let answer = await task.value
        inFlight[key] = nil
        if answer.trailer != .unreachable { cached[key] = (answer, now()) }
        return answer
    }

    public func forget(_ id: MediaIdentifier) async {
        cached = cached.filter { $0.key.id != id }
    }

    private static func discover(_ id: MediaIdentifier, tmdbKey: String?, lookup: Lookup,
                                 floorKey: FloorKey?) async -> TrailerAnswer {
        // Beside the add-on lookup, not after it: serializing them made every add-on miss delay a TMDB trailer that
        // could already have been playing. Not awaited (and so cancelled) when the add-ons answer.
        async let floor: (key: String?, failed: Bool) = {
            guard tmdbKey == nil, let floorKey else { return (nil, false) }
            do { return (try await floorKey(id), false) } catch { return (nil, true) }
        }()
        let found = await lookup(id, tmdbKey)
        switch found.trailer {
        case .inline, .youtube: return found
        case .none, .unreachable: break
        }
        let discovered = await floor
        if let key = tmdbKey ?? discovered.key { return TrailerAnswer(.youtube(key)) }
        // Nothing playable and discovery did not finish: say so rather than claim "no trailer".
        if found.trailer == .unreachable || discovered.failed { return TrailerAnswer(.unreachable) }
        return TrailerAnswer(.none)
    }

    private static func ttl(for trailer: ResolvedTrailer) -> TimeInterval {
        if case .none = trailer { return failureTTL }
        return ttl
    }
}
