import DenKit
import Foundation
import Testing
@testable import Den

/// The billboard prepares the visible slide's trailer first, then — once it plays — the slides either side, and hands
/// players from slide to slide: never more than three for a billboard's life.
@Suite("Featured trailers")
@MainActor
struct FeaturedTrailersTests {
    /// Five slides; the pager wraps, so slide 1's neighbours are 2 and 5.
    private func slide(_ n: Int) -> MediaIdentifier { MediaIdentifier(n, .movie) }
    private func neighbours(of n: Int) -> [MediaIdentifier] { [slide(n % 5 + 1), slide((n + 3) % 5 + 1)] }

    private final class Resolutions { var ids: [MediaIdentifier] = [] }

    private func trailers(_ log: Resolutions) -> FeaturedTrailers {
        FeaturedTrailers { id in
            log.ids.append(id)
            return [URL(fileURLWithPath: "/tmp/den-featured-trailer-\(id.id.rawValue).mp4")]
        }
    }

    /// What the billboard does on a page change: pause, then show the slide (prepared or loaded).
    private func show(_ n: Int, on trailers: FeaturedTrailers) async -> TrailerPlayerModel? {
        let window = trailers.replaceWindow(current: slide(n), neighbours: neighbours(of: n))
        guard let model = await trailers.load(slide(n), in: window) else { return nil }
        trailers.present(slide(n), in: window)
        return model
    }

    @Test("the first load prepares only the visible slide's trailer")
    func firstLoadPreparesOne() async throws {
        let log = Resolutions()
        let trailers = trailers(log)
        _ = try #require(await show(1, on: trailers))
        #expect(Set(trailers.prepared.keys) == [slide(1)])
        #expect(log.ids == [slide(1)])
        trailers.release()
    }

    @Test("once it plays, exactly the slides either side are prepared, paused")
    func startedPreparesNeighbours() async throws {
        let log = Resolutions()
        let trailers = trailers(log)
        let shown = try #require(await show(1, on: trailers))
        trailers.started(slide(1))
        await trailers.neighboursPrepared()
        #expect(Set(trailers.prepared.keys) == [slide(1), slide(2), slide(5)])
        #expect(Set(log.ids) == [slide(1), slide(2), slide(5)] && log.ids.count == 3)
        for (id, model) in trailers.prepared where id != slide(1) {
            #expect(model !== shown && model.player.rate == 0, "a neighbour is prepared paused")
        }
        trailers.release()
    }

    @Test("sliding shows the prepared player and hands the slide that left the window's player to the new neighbour")
    func slidingReusesPlayers() async throws {
        let log = Resolutions()
        let trailers = trailers(log)
        _ = try #require(await show(1, on: trailers))
        trailers.started(slide(1))
        await trailers.neighboursPrepared()
        let (one, two, five) = try (#require(trailers.prepared[slide(1)]), #require(trailers.prepared[slide(2)]),
                                    #require(trailers.prepared[slide(5)]))

        let shown = try #require(await show(2, on: trailers))
        #expect(shown === two, "the prepared player is the one shown")
        #expect(log.ids.count == 3, "nothing resolved again for a prepared slide")

        trailers.started(slide(2))
        await trailers.neighboursPrepared()
        #expect(Set(trailers.prepared.keys) == [slide(1), slide(2), slide(3)])
        #expect(trailers.prepared[slide(1)] === one)
        #expect(trailers.prepared[slide(3)] === five, "slide 5 left the window; its player now holds slide 3")
        #expect(log.ids.last == slide(3))
        trailers.release()
    }

    @Test("paging all the way round the billboard uses three players in all")
    func threePlayersForTheBillboardsLife() async throws {
        let log = Resolutions()
        let trailers = trailers(log)
        var seen = Set<ObjectIdentifier>()
        for n in [1, 2, 3, 4, 5, 1, 5, 4] {
            let model = try #require(await show(n, on: trailers))
            seen.insert(ObjectIdentifier(model))
            trailers.started(slide(n))
            await trailers.neighboursPrepared()
            #expect(trailers.prepared.count == 3)
            trailers.prepared.values.forEach { seen.insert(ObjectIdentifier($0)) }
        }
        #expect(seen.count == 3)
        trailers.release()
    }

    @Test("a late visible resolution cannot reuse a player from its replacement window")
    func lateVisibleResolutionIsInert() async throws {
        let resolver = HeldResolutions(immediate: [slide(1), slide(2), slide(5)])
        let trailers = FeaturedTrailers(resolve: resolver.resolve)
        _ = try #require(await show(1, on: trailers))
        trailers.started(slide(1))
        await trailers.neighboursPrepared()
        let replacement = try #require(trailers.prepared[slide(2)])
        let replacementItem = replacement.player.currentItem

        let oldWindow = trailers.replaceWindow(current: slide(4), neighbours: neighbours(of: 4))
        let late = Task { @MainActor in await trailers.load(slide(4), in: oldWindow) }
        await resolver.waitForRequest(slide(4))
        let newWindow = trailers.replaceWindow(current: slide(2), neighbours: neighbours(of: 2))
        trailers.present(slide(2), in: newWindow)

        resolver.release(slide(4))
        #expect(await late.value == nil)
        #expect(trailers.prepared[slide(2)] === replacement)
        #expect(replacement.player.currentItem === replacementItem)
        #expect(trailers.prepared[slide(4)] == nil)
        #expect(trailers.prepared.count == 3)
        trailers.release()
    }

    @Test("a cancelled late neighbour cannot mutate a replacement window")
    func lateNeighbourResolutionIsInert() async throws {
        let resolver = HeldResolutions(immediate: [slide(1), slide(4)])
        let trailers = FeaturedTrailers(resolve: resolver.resolve)
        let initial = try #require(await show(1, on: trailers))
        trailers.started(slide(1))
        await resolver.waitForRequest(slide(2))

        let replacement = try #require(await show(4, on: trailers))
        let replacementItem = replacement.player.currentItem
        #expect(replacement === initial, "the retired visible player is reused by the replacement window")
        resolver.release(slide(2))
        await resolver.waitForReturn(slide(2))
        await Task.yield()

        #expect(trailers.prepared[slide(4)] === replacement)
        #expect(replacement.player.currentItem === replacementItem)
        #expect(trailers.prepared[slide(2)] == nil)
        #expect(Set(trailers.prepared.keys) == [slide(4)])
        trailers.release()
    }

    @Test("release makes a cancellation-insensitive resolution unable to resurrect a player")
    func releaseRejectsLateResolution() async {
        let resolver = HeldResolutions()
        let trailers = FeaturedTrailers(resolve: resolver.resolve)
        let window = trailers.replaceWindow(current: slide(3), neighbours: neighbours(of: 3))
        let late = Task { @MainActor in await trailers.load(slide(3), in: window) }
        await resolver.waitForRequest(slide(3))

        trailers.release()
        resolver.release(slide(3))

        #expect(await late.value == nil)
        #expect(trailers.prepared.isEmpty)
    }

    @Test("duplicate completions share the first player without reloading it")
    func duplicateCompletionDoesNotChurnPlayer() async throws {
        let resolver = HeldResolutions()
        let trailers = FeaturedTrailers(resolve: resolver.resolve)
        let window = trailers.replaceWindow(current: slide(1), neighbours: neighbours(of: 1))
        let first = Task { @MainActor in await trailers.load(slide(1), in: window) }
        await resolver.waitForRequest(slide(1))
        let duplicate = Task { @MainActor in await trailers.load(slide(1), in: window) }
        await resolver.waitForRequest(slide(1), count: 2)

        resolver.release(slide(1), urlSuffix: "first")
        let model = try #require(await first.value)
        let firstItem = try #require(model.player.currentItem)
        resolver.release(slide(1), urlSuffix: "duplicate")

        #expect(await duplicate.value === model)
        #expect(model.player.currentItem === firstItem)
        #expect(trailers.prepared.count == 1)
        trailers.release()
    }
}

/// A trailer resolver whose requests are released in the test's chosen order. Checked continuations deliberately
/// ignore task cancellation, matching a provider whose request has already left the process.
@MainActor
private final class HeldResolutions {
    private let immediate: Set<MediaIdentifier>
    private var requests: [MediaIdentifier: Int] = [:]
    private var returns: [MediaIdentifier: Int] = [:]
    private var held: [MediaIdentifier: [CheckedContinuation<[URL]?, Never>]] = [:]
    private var requestWaiters: [MediaIdentifier: [(Int, CheckedContinuation<Void, Never>)]] = [:]
    private var returnWaiters: [MediaIdentifier: [(Int, CheckedContinuation<Void, Never>)]] = [:]

    init(immediate: Set<MediaIdentifier> = []) { self.immediate = immediate }

    func resolve(_ id: MediaIdentifier) async -> [URL]? {
        requests[id, default: 0] += 1
        Self.resumeSatisfied(&requestWaiters, id: id, count: requests[id, default: 0])
        if immediate.contains(id) { return [url(id)] }
        let answer = await withCheckedContinuation { held[id, default: []].append($0) }
        returns[id, default: 0] += 1
        Self.resumeSatisfied(&returnWaiters, id: id, count: returns[id, default: 0])
        return answer
    }

    func waitForRequest(_ id: MediaIdentifier, count: Int = 1) async {
        guard requests[id, default: 0] < count else { return }
        await withCheckedContinuation { requestWaiters[id, default: []].append((count, $0)) }
    }

    func waitForReturn(_ id: MediaIdentifier, count: Int = 1) async {
        guard returns[id, default: 0] < count else { return }
        await withCheckedContinuation { returnWaiters[id, default: []].append((count, $0)) }
    }

    func release(_ id: MediaIdentifier, urlSuffix: String = "answer") {
        let continuation = held[id]?.removeFirst()
        continuation?.resume(returning: [url(id, suffix: urlSuffix)])
    }

    private func url(_ id: MediaIdentifier, suffix: String = "immediate") -> URL {
        URL(fileURLWithPath: "/tmp/den-featured-trailer-\(id.id.rawValue)-\(suffix).mp4")
    }

    private static func resumeSatisfied(
        _ waiters: inout [MediaIdentifier: [(Int, CheckedContinuation<Void, Never>)]],
        id: MediaIdentifier,
        count: Int
    ) {
        let ready = waiters[id, default: []].filter { $0.0 <= count }
        waiters[id] = waiters[id, default: []].filter { $0.0 > count }
        ready.forEach { $0.1.resume() }
    }
}
