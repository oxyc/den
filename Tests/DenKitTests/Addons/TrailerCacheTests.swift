import Foundation
import Testing
@testable import DenKit

/// Both clients resolve trailers through this one cache: repeat asks must not each hit the add-on, concurrent
/// asks share one fan-out, and the TMDB floor and the add-on's YouTube fallback are decided here.
@Suite("TrailerCache: one trailer resolver for every client", .timeLimit(.minutes(1)))
struct TrailerCacheTests {
    private actor Counting {
        private(set) var calls = 0
        private(set) var floorCalls = 0
        /// Every lookup that arrives while held waits here, so a cache that starts a second lookup is released
        /// with the first instead of leaving it suspended forever.
        private var gates: [CheckedContinuation<Void, Never>] = []
        private var holding = false
        let answer: TrailerAnswer

        init(_ answer: TrailerAnswer) { self.answer = answer }
        init(_ trailer: ResolvedTrailer) { self.answer = TrailerAnswer(trailer) }

        func lookup() async -> TrailerAnswer {
            calls += 1
            if holding { await withCheckedContinuation { gates.append($0) } }
            return answer
        }

        func floor() { floorCalls += 1 }
        func hold() { holding = true }
        func release() {
            holding = false
            let waiting = gates
            gates = []
            for gate in waiting { gate.resume() }
        }
    }

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    private struct FloorDown: Error {}

    private let id = MediaIdentifier(42, .movie)
    private let inline = ResolvedTrailer.inline([URL(string: "http://reel.local/a.mp4")!])

    private func cache(_ upstream: Counting, clock: Clock = Clock(),
                       floor: TrailerCache.FloorKey? = nil) -> TrailerCache {
        TrailerCache(lookup: { _, _ in await upstream.lookup() }, floorKey: floor, now: { clock.now })
    }

    @Test("a repeat ask is served from cache")
    func repeatIsCached() async {
        let upstream = Counting(inline)
        let trailers = cache(upstream)

        for _ in 0..<5 { _ = await trailers.resolve(id, tmdbKey: nil) }

        #expect(await upstream.calls == 1)
    }

    @Test("concurrent asks for the same title share one lookup")
    func concurrentAsksCoalesce() async {
        let upstream = Counting(inline)
        await upstream.hold()
        let trailers = cache(upstream)

        // Many askers while the first lookup is held: each must join it, so a cache with no dedupe reaches the
        // lookup more than once (and every held lookup is released below, so that fails instead of hanging). An
        // asker that arrives after the release is served from the cache, which is why there are many.
        let askers = Task {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<20 { group.addTask { _ = await trailers.resolve(id, tmdbKey: nil) } }
            }
        }
        while await upstream.calls == 0 { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }
        await upstream.release()
        await askers.value

        #expect(await upstream.calls == 1)
    }

    @Test("the cache expires, so a trailer isn't pinned forever")
    func expires() async {
        let upstream = Counting(inline)
        let clock = Clock()
        let trailers = cache(upstream, clock: clock)

        _ = await trailers.resolve(id, tmdbKey: nil)
        clock.now = clock.now.addingTimeInterval(601)
        _ = await trailers.resolve(id, tmdbKey: nil)

        #expect(await upstream.calls == 2)
    }

    @Test("a failure is retried sooner than a success is refreshed")
    func failureRetriesSooner() async {
        let upstream = Counting(.none)
        let clock = Clock()
        let trailers = cache(upstream, clock: clock)

        _ = await trailers.resolve(id, tmdbKey: nil)
        clock.now = clock.now.addingTimeInterval(121)   // past the failure TTL, well inside the success one
        _ = await trailers.resolve(id, tmdbKey: nil)

        #expect(await upstream.calls == 2)
    }

    @Test("an unreachable discovery is never remembered, so an immediate retry asks again (#917)")
    func unreachableIsNotCached() async {
        let upstream = Counting(.unreachable)
        let trailers = cache(upstream)

        _ = await trailers.resolve(id, tmdbKey: nil)
        _ = await trailers.resolve(id, tmdbKey: nil)

        #expect(await upstream.calls == 2)
    }

    @Test("forget drops the remembered answer, so a retry re-resolves an expired capability (#917)")
    func forgetForcesReResolve() async {
        let upstream = Counting(inline)
        let trailers = cache(upstream)

        _ = await trailers.resolve(id, tmdbKey: nil)
        await trailers.forget(id)
        _ = await trailers.resolve(id, tmdbKey: nil)
        _ = await trailers.resolve(MediaIdentifier(43, .movie), tmdbKey: nil)

        #expect(await upstream.calls == 3)
    }

    @Test("a different tmdb key is a different question")
    func keyedByTMDBKey() async {
        let upstream = Counting(inline)
        let trailers = cache(upstream)

        _ = await trailers.resolve(id, tmdbKey: nil)
        _ = await trailers.resolve(id, tmdbKey: "abc")

        #expect(await upstream.calls == 2)
    }

    @Test("with no add-on trailer and no key in hand, the TMDB floor supplies the YouTube answer")
    func floorSuppliesYouTube() async {
        let upstream = Counting(.none)
        let trailers = cache(upstream, floor: { _ in "floorKey" })

        #expect(await trailers.resolve(id, tmdbKey: nil) == .youtube("floorKey"))
    }

    @Test("a key already in hand is used, and the floor is not consulted for it")
    func keyInHandSkipsFloor() async {
        let upstream = Counting(.none)
        let probe = Counting(.none)
        let trailers = cache(upstream, floor: { _ in await probe.floor(); return "floorKey" })

        #expect(await trailers.resolve(id, tmdbKey: "given") == .youtube("given"))
        #expect(await probe.floorCalls == 0)
    }

    @Test("an add-on trailer wins over the floor")
    func addonWinsOverFloor() async {
        let upstream = Counting(inline)
        let trailers = cache(upstream, floor: { _ in "floorKey" })

        #expect(await trailers.resolve(id, tmdbKey: nil) == inline)
    }

    @Test("a floor that could not be asked is not 'no trailer': it stays retryable")
    func floorFailureIsUnreachable() async {
        let upstream = Counting(.none)
        let trailers = cache(upstream, floor: { _ in throw FloorDown() })

        #expect(await trailers.resolve(id, tmdbKey: nil) == .unreachable)
        #expect(await trailers.resolve(id, tmdbKey: nil) == .unreachable)
        #expect(await upstream.calls == 2)
    }

    @Test("a floor that answered nothing and add-ons that answered nothing is a remembered 'none'")
    func floorEmptyIsNone() async {
        let upstream = Counting(.none)
        let trailers = cache(upstream, floor: { _ in nil })

        #expect(await trailers.resolve(id, tmdbKey: nil) == .none)
        _ = await trailers.resolve(id, tmdbKey: nil)
        #expect(await upstream.calls == 1)
    }

    @Test("an inline answer keeps the add-on's YouTube id as its fallback")
    func inlineKeepsAddonYouTubeFallback() async {
        let upstream = Counting(TrailerAnswer(inline, youtubeFallback: "addonYT"))
        let trailers = cache(upstream)

        let answer = await trailers.answer(id, tmdbKey: "tmdb")
        #expect(answer.trailer == inline)
        #expect(answer.youtubeFallback == "addonYT")
        // Served from the cache, the fallback is still there.
        #expect(await trailers.answer(id, tmdbKey: "tmdb").youtubeFallback == "addonYT")
    }
}
