import Foundation
import Synchronization
import Testing
@testable import DenKit

/// "Check for sources again" end to end through the device cache: a fresh ask reaches the addon even while a
/// cached list stands, carries `fresh=1`, and leaves the plain address holding the new list.
@Suite("Fresh stream lists")
struct FreshStreamsTests {
    private let empty = MockHTTPClient.Stub.json(#"{"streams":[]}"#)
        .with(headers: ["Cache-Control": "private, max-age=300, stale-while-revalidate=300"])
    private let found = MockHTTPClient.Stub.json(#"{"streams":[{"title":"S02E01 1080p","url":"https://cdn.example/a.mkv"}]}"#)
        .with(headers: ["Cache-Control": "private, max-age=300, stale-while-revalidate=300"])

    /// A client for Den's managed service: `fresh` and `allowCinema` are Den extensions sent only there.
    static func hearth(_ http: any HTTPClient, _ base: String) -> AddonClient {
        let baseURL = URL(string: base)!
        return AddonClient(httpClient: http, baseURL: baseURL,
                           hearthManifestURL: baseURL.appendingPathComponent("manifest.json"))
    }

    private func rig() -> (AddonClient, MockHTTPClient) {
        let mock = MockHTTPClient().onSequence("/stream/", [empty, found])
        let store = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("den-fresh-\(UUID().uuidString)"))
        let cached = CachingHTTPClient(wrapping: mock, store: store, ttl: 60)
        return (Self.hearth(cached, "http://127.0.0.1:8080/cfg"), mock)
    }

    @Test("a third-party addon gets a stock request: no Den query items or headers, still past the device cache")
    func test_thirdPartyGetsNoDenExtensions() async throws {
        let mock = MockHTTPClient().on("/stream/", found)
        let client = AddonClient(httpClient: mock, baseURL: URL(string: "https://addon.example/cfg")!,
                                 sourcePresentationLocale: "sv-SE")
        let result = try await client.streamsResult(type: .movie, id: "tt1", fresh: true, earlyAnswer: true,
                                                    allowCinemaRecordings: true)

        let request = try #require(mock.lastRequest)
        #expect(request.url?.query == nil)
        #expect(request.value(forHTTPHeaderField: AddonClient.earlyAnswerHeader) == nil)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(result.cacheWarm == nil, "the request already was the plain one")
        #expect(!client.requestsSourcePresentation)
    }

    @Test("an admitted fresh result returns before its explicitly owned plain cache warm")
    func test_freshBypassesTheDeviceCache() async throws {
        let (client, mock) = rig()
        #expect(try await client.streamsResult(type: .tv, id: "tt1:2:1").streams.isEmpty)
        #expect(try await client.streamsResult(type: .tv, id: "tt1:2:1").streams.isEmpty)
        #expect(mock.requestCount == 1, "a plain repeat is a cache hit")

        let fresh = try await client.streamsResult(type: .tv, id: "tt1:2:1", fresh: true)
        #expect(fresh.streams.count == 1)
        #expect(fresh.refreshAdmission == .admitted)
        #expect(fresh.cacheWarm != nil)
        var asked = mock.allRequests
        #expect(asked.count == 2, "returning the fresh list does not await or even start the plain warm")
        #expect(asked[1].url?.query == "fresh=1")
        #expect(asked[1].cachePolicy == .reloadIgnoringLocalCacheData)

        let owner = AddonStreamCacheWarmOwner(scope: "profile-a")
        owner.start(fresh.cacheWarm, scope: "profile-a")
        await eventually { mock.requestCount == 3 }
        asked = mock.allRequests
        guard asked.count == 3 else {
            Issue.record("the accepted owner did not start the cache warm")
            return
        }
        #expect(asked[2].url?.query == nil)

        var cachedCount = 0
        for _ in 0..<200 where cachedCount != 1 {
            cachedCount = try await client.streamsResult(type: .tv, id: "tt1:2:1").streams.count
            if cachedCount != 1 { try await Task.sleep(for: .milliseconds(1)) }
        }
        #expect(cachedCount == 1)
        #expect(mock.requestCount == 3, "the next plain ask is served the new list from the cache")
    }

    @Test("cinema recovery is an explicit query and does not alter an ordinary stream request")
    func test_cinemaRecoveryQueryIsIsolated() async throws {
        let mock = MockHTTPClient().on("/stream/", found)
        let client = Self.hearth(mock, "https://addon.example/cfg")

        _ = try await client.streamsResult(type: .movie, id: "tt1")
        _ = try await client.streamsResult(type: .movie, id: "tt1", allowCinemaRecordings: true)
        _ = try await client.streamsResult(
            type: .movie, id: "tt1", fresh: true, allowCinemaRecordings: true
        )

        let requests = mock.allRequests
        #expect(requests.map { $0.url?.query } == [nil, "allowCinema=1", "fresh=1&allowCinema=1"])
        #expect(requests[0].cachePolicy == .useProtocolCachePolicy)
        #expect(requests[1].cachePolicy == .useProtocolCachePolicy)
        #expect(requests[2].cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("an accepted warm retains the transient client that minted it")
    func test_transientClientSurvivesUntilCacheWarm() async throws {
        let mock = MockHTTPClient().on("/stream/", found)
        let warm = try await transientCacheWarm(using: mock)
        let owner = AddonStreamCacheWarmOwner(scope: "profile-a")

        owner.start(warm, scope: "profile-a")
        await eventually { mock.requestCount == 2 }

        let asked = mock.allRequests
        #expect(asked.count == 2, "the warm must outlive the resolver's local AddonClient")
        #expect(asked.first?.url?.query == "fresh=1")
        #expect(asked.last?.url?.query == nil)
        #expect(asked.last?.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test(arguments: [false, true])
    func test_limitedRetainsBodyOnlyAsStaleEvidence(nonempty: Bool) async throws {
        let body = nonempty ? found : empty
        let limited = body.with(headers: ["X-Den-Fresh": " Limited "])
        let mock = MockHTTPClient().on("/stream/", limited)
        let addon = Self.hearth(mock, "http://127.0.0.1:8080/cfg")

        let result = try await addon.streamsResult(type: .tv, id: "tt1:2:1", fresh: true)

        #expect(result.refreshAdmission == .limited)
        #expect(result.streams.isEmpty == !nonempty)
        #expect(result.cacheWarm == nil)
        #expect(mock.requestCount == 1, "a refused rebuild must not warm the plain URL")
    }

    @Test("one limited addon refuses the combined rebuild and discards every fresh body")
    func test_resolverPropagatesLimitedSeparatelyFromCoverage() async throws {
        let limited = MockHTTPClient().on(
            "/stream/", found.with(headers: ["X-Den-Fresh": "limited"])
        )
        let admitted = MockHTTPClient().on("/stream/", found)
        let resolver = AddonResolver(
            addons: [
                AddonClient(httpClient: limited, baseURL: URL(string: "https://limited.example/cfg")!),
                AddonClient(httpClient: admitted, baseURL: URL(string: "https://admitted.example/cfg")!),
            ],
            idResolver: IDResolver(source: AddonResolverTests.FakeIDSource(imdb: IMDbID("tt1")))
        )

        let result = await resolver.resolveResult(
            MediaIdentifier(9, .tv), season: 2, episode: 1, fresh: true
        )

        #expect(result.outcome == .refreshLimited)
        #expect(result.refreshAdmission == .limited)
        #expect(result.cacheWarm == nil)
        #expect(limited.requestCount == 1)
        #expect(admitted.requestCount == 1)
    }

    @Test("profile replacement refuses a late old-authority warm")
    func test_cacheWarmOwnerRejectsReplacedAuthority() async throws {
        let mock = MockHTTPClient().on("/stream/", found)
        let addon = Self.hearth(mock, "https://addon.example/cfg")
        let result = try await addon.streamsResult(type: .movie, id: "tt1", fresh: true)
        #expect(mock.requestCount == 1)

        let owner = AddonStreamCacheWarmOwner(scope: "profile-a")
        owner.activate("profile-b")
        owner.start(result.cacheWarm, scope: "profile-a")
        for _ in 0..<20 { await Task.yield() }

        #expect(mock.requestCount == 1)
    }

    @Test("repeated activation of the current authority does not restart or cancel its warm",
          .timeLimit(.minutes(1)))
    func test_cacheWarmOwnerSameAuthorityActivationIsFree() async {
        let warm = CacheWarmHold()
        let owner = AddonStreamCacheWarmOwner(scope: "profile-a:addons-1")
        owner.start(AddonStreamCacheWarm { await warm.run() }, scope: "profile-a:addons-1")
        #expect(await warm.waitUntilEntered(), "the accepted warm did not enter before the test deadline")

        owner.activate("profile-a:addons-1")
        owner.activate("profile-a:addons-1")
        for _ in 0..<20 { await Task.yield() }
        #expect(!(await warm.wasCancelled()))

        owner.cancel()
        #expect(await warm.waitUntilCancelled(), "the owned warm did not receive cancellation")
    }

    @Test("a late old-scope offer cannot cancel or replace the current held warm", .timeLimit(.minutes(1)))
    func test_lateOldWarmCannotRestoreScope() async {
        let current = CacheWarmHold()
        let old = CacheWarmHold()
        let owner = AddonStreamCacheWarmOwner(scope: "profile-a:addons-1")
        owner.activate("profile-a:addons-2")
        owner.start(AddonStreamCacheWarm { await current.run() }, scope: "profile-a:addons-2")
        #expect(await current.waitUntilEntered(), "the current warm did not enter before the test deadline")

        owner.start(AddonStreamCacheWarm { await old.run() }, scope: "profile-a:addons-1")
        for _ in 0..<20 { await Task.yield() }
        #expect(!(await old.hasEntered()))
        #expect(!(await current.wasCancelled()))

        owner.cancel()
        #expect(await current.waitUntilCancelled(), "the current warm did not receive cancellation")
    }

    @Test("the resolver passes fresh through to every addon")
    func test_resolverPassesFresh() async throws {
        let mock = MockHTTPClient().on("/stream/", found)
        let addon = Self.hearth(mock, "http://127.0.0.1:8080/cfg")
        let resolver = AddonResolver(addons: [addon], idResolver: IDResolver(source: AddonResolverTests.FakeIDSource(imdb: IMDbID("tt1"))))
        _ = await resolver.resolveOutcome(MediaIdentifier(9, .tv), season: 2, episode: 1, fresh: true)
        #expect(mock.requestedURLs.first?.hasSuffix("?fresh=1") == true)
        _ = await resolver.resolveOutcome(MediaIdentifier(9, .tv), season: 2, episode: 1)
        #expect(mock.requestedURLs.last?.contains("fresh") == false)
    }

    private func eventually(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(1)) }
    }

    private func transientCacheWarm(using http: any HTTPClient) async throws -> AddonStreamCacheWarm? {
        let client = Self.hearth(http, "http://127.0.0.1:8080/cfg")
        return try await client.streamsResult(type: .tv, id: "tt1:2:1", fresh: true).cacheWarm
    }
}

/// The cancellation handler records delivery synchronously, then the operation publishes a buffered finish signal.
/// This proves teardown without making a one-second executor-latency window part of the owner contract.
private final class CacheWarmHold: @unchecked Sendable {
    private struct State {
        var entered = false
        var cancelled = false
        var finished = false
    }

    private let state = Mutex(State())
    private let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let finished: AsyncStream<Void>
    private let finishedContinuation: AsyncStream<Void>.Continuation

    init() {
        let entered = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.entered = entered.stream
        enteredContinuation = entered.continuation
        let finished = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.finished = finished.stream
        finishedContinuation = finished.continuation
    }

    func run() async {
        let firstEntry = state.withLock { state in
            defer { state.entered = true }
            return !state.entered
        }
        if firstEntry { enteredContinuation.yield(()) }
        let (hold, holdContinuation) = AsyncStream.makeStream(of: Void.self)
        await withTaskCancellationHandler {
            for await _ in hold {}
        } onCancel: {
            state.withLock { $0.cancelled = true }
            holdContinuation.finish()
        }
        state.withLock { $0.finished = true }
        finishedContinuation.yield(())
    }

    func waitUntilEntered() async -> Bool {
        if state.withLock({ $0.entered }) { return true }
        for await _ in entered { return true }
        return state.withLock { $0.entered }
    }

    func waitUntilCancelled() async -> Bool {
        if state.withLock({ $0.finished }) { return state.withLock { $0.cancelled } }
        for await _ in finished { return state.withLock { $0.cancelled } }
        return false
    }

    func hasEntered() async -> Bool { state.withLock { $0.entered } }
    func wasCancelled() async -> Bool { state.withLock { $0.cancelled } }
}
