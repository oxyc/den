import DenKit
import Foundation
import Synchronization
import Testing

// The production-path authority regressions live with the resolver suite whose held transport they exercise.
// swiftlint:disable file_length
@testable import Den

@Suite("StreamResolver — coalesces stream resolution")
// swiftlint:disable:next type_body_length
struct StreamResolverTests {
    private actor Gate {
        private var held = false
        private var released = false
        private var blockers: [CheckedContinuation<Void, Never>] = []
        private var observers: [CheckedContinuation<Void, Never>] = []

        func hold() async {
            guard !released else { return }
            held = true
            let waiting = observers
            observers.removeAll()
            waiting.forEach { $0.resume() }
            await withCheckedContinuation { blockers.append($0) }
        }

        func waitUntilHeld() async {
            guard !held else { return }
            await withCheckedContinuation { observers.append($0) }
        }

        func release() {
            released = true
            let waiting = blockers
            blockers.removeAll()
            waiting.forEach { $0.resume() }
        }
    }

    /// A fake inner provider that counts how many times it actually resolves.
    final class CountingSources: SourcesProviding, @unchecked Sendable {
        nonisolated(unsafe) var calls = 0
        private let result: SourcesResolution
        init(_ result: SourcesResolution) { self.result = result }
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution { calls += 1; return result }
        func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
            calls += 1; return result
        }
    }

    private actor ScopeBox {
        private var value: StreamResolutionScope
        init(_ value: StreamResolutionScope) { self.value = value }
        func get() -> StreamResolutionScope { value }
        func set(_ value: StreamResolutionScope) { self.value = value }
    }

    private actor AuthorityBox {
        private var value: StreamResolutionAuthority
        init(_ value: StreamResolutionAuthority) { self.value = value }
        func get() -> StreamResolutionAuthority { value }
        func set(_ value: StreamResolutionAuthority) { self.value = value }
    }

    /// Captures one value, then holds its return so a resolver key is suspended after admission inputs were read but
    /// before the StreamResolver actor can install a flight. Retirement/invalidation can therefore finish first.
    private actor HeldValue<Value: Sendable> {
        let capture = Gate()
        private var value: Value
        private var holdsNext = true

        init(_ value: Value) { self.value = value }

        func get() async -> Value {
            let captured = value
            if holdsNext {
                holdsNext = false
                await capture.hold()
            }
            return captured
        }

        func set(_ value: Value) { self.value = value }
    }

    private actor HeldSequenceSources: SourcesProviding {
        let first = Gate()
        private(set) var calls = 0

        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
            calls += 1
            let call = calls
            if call == 1 { await first.hold() } // deliberately ignores task cancellation
            return answer(call == 1 ? "old" : "new")
        }

        private func answer(_ name: String) -> SourcesResolution {
            .streams([RankedStream(
                stream: AddonStream(id: name, url: URL(string: "https://x/\(name)")!, title: name,
                                    behaviorHints: .none),
                metadata: StreamMetadata()
            )])
        }
    }

    private final class HeldRecheckSources: SourcesProviding, @unchecked Sendable {
        nonisolated(unsafe) var fresh = 0
        nonisolated(unsafe) var plain = 0
        let first = Gate()

        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
            plain += 1
            return answer("plain")
        }
        func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
            plain += 1
            return answer("plain")
        }
        func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution {
            fresh += 1
            let request = fresh
            if request == 1 { await first.hold() }
            return answer(request == 1 ? "A" : "B")
        }
        private func answer(_ id: String) -> SourcesResolution {
            .streams([RankedStream(
                stream: AddonStream(id: id, url: URL(string: "https://x/\(id)")!, title: id,
                                    behaviorHints: .none),
                metadata: StreamMetadata()
            )])
        }
    }

    /// Mirrors AddonSourcesProvider's language-sensitive final ordering while keeping this regression independent
    /// of HTTP/addon fixtures: it proves both live preference lookup and the coalescer's profile-scoped key.
    private final class LanguageSources: ProfileScopedSourcesProviding, @unchecked Sendable {
        nonisolated(unsafe) var calls = 0
        let preferred: @Sendable () async -> String?

        init(preferred: @escaping @Sendable () async -> String?) { self.preferred = preferred }

        func sources(for id: MediaIdentifier) async -> [RankedStream] {
            guard case .streams(let streams, _) = await resolveSources(for: id) else { return [] }
            return streams
        }

        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .available }

        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution {
            resolution(preferred: await preferred())
        }

        func resolveSources(for id: MediaIdentifier, scope: StreamResolutionScope) async -> SourcesResolution {
            resolution(preferred: scope.preferredAudioLanguage)
        }

        func resolveSources(for id: MediaIdentifier, season: Int, episode: Int,
                            scope: StreamResolutionScope) async -> SourcesResolution {
            resolution(preferred: scope.preferredAudioLanguage)
        }

        private func resolution(preferred: String?) -> SourcesResolution {
            calls += 1
            let all = [stream("English", "en"), stream("Finnish", "fi")]
            let ordered = all.sorted { lhs, rhs in
                (lhs.stream.id == preferred) && (rhs.stream.id != preferred)
            }
            return .streams(ordered)
        }

        private func stream(_ title: String, _ language: String) -> RankedStream {
            var metadata = StreamMetadata()
            metadata.wasProbed = true
            metadata.audioLanguages = [language]
            return RankedStream(stream: AddonStream(id: language, url: URL(string: "https://x/\(language)")!,
                                                    title: title, behaviorHints: .none),
                                metadata: metadata)
        }
    }

    @Test("a settled resolve is cached within the TTL — one inner fan-out for repeats")
    func test_cachesSettled() async {
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(1, .movie)
        _ = await resolver.resolveSources(for: id)
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 1)
    }

    @Test("one cancelled coalesced waiter does not abort the waiter that still owns the fan-out")
    func test_oneWaiterCancellation() async {
        let inner = HeldSequenceSources()
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(201, .movie)
        let leaving = Task { await resolver.resolveSources(for: id) }
        await inner.first.waitUntilHeld()
        let staying = Task { await resolver.resolveSources(for: id) }
        while await resolver.waiting(for: id) != 2 { await Task.yield() }

        leaving.cancel()
        guard case .cancelled = await leaving.value else {
            Issue.record("a cancelled waiter must get only the transient cancellation answer"); return
        }
        await inner.first.release()
        guard case .streams(let streams, _) = await staying.value else {
            Issue.record("the remaining waiter should receive the shared answer"); return
        }
        #expect(streams.map(\.stream.id) == ["old"])
        #expect(await inner.calls == 1)
    }

    @Test("retirement wakes every coalesced waiter and an ignored late A answer cannot publish into replacement A")
    func test_retirementFencesIgnoredCancellationAndABA() async {
        let a0 = StreamResolutionAuthority(
            scope: StreamResolutionScope(profileID: "A", preferredAudioLanguage: "en"), generation: 0)
        let authority = AuthorityBox(a0)
        let inner = HeldSequenceSources()
        let resolver = StreamResolver(inner: inner, ttl: 90, resolutionAuthority: { await authority.get() })
        let id = MediaIdentifier(202, .movie)
        let first = Task { await resolver.resolveSources(for: id) }
        await inner.first.waitUntilHeld()
        let joined = Task { await resolver.resolveSources(for: id) }
        while await resolver.waiting(for: id) != 2 { await Task.yield() }

        let a1 = StreamResolutionAuthority(scope: a0.scope, generation: 1)
        await authority.set(a1)
        await resolver.retire(StreamScopeRetirement(authority: a0, purgeSettled: false))
        guard case .cancelled = await first.value, case .cancelled = await joined.value else {
            Issue.record("retirement must not turn cancellation into a source verdict"); return
        }

        guard case .streams(let replacement, _) = await resolver.resolveSources(for: id) else {
            Issue.record("replacement A should start immediately"); return
        }
        #expect(replacement.map(\.stream.id) == ["new"])
        await inner.first.release()
        await Task.yield()
        guard case .streams(let cached, _) = await resolver.resolveSources(for: id) else {
            Issue.record("replacement A's answer should remain authoritative"); return
        }
        #expect(cached.map(\.stream.id) == ["new"])
        #expect(await inner.calls == 2)
    }

    @Test("a key resuming after retirement's empty sweep cannot admit old work")
    func test_retirementBeforeFlightAdmission() async {
        let a0 = StreamResolutionAuthority(
            scope: StreamResolutionScope(profileID: "A", preferredAudioLanguage: "en"), generation: 0)
        let authority = HeldValue(a0)
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 90, resolutionAuthority: { await authority.get() })
        let id = MediaIdentifier(205, .movie)
        let old = Task { await resolver.resolveSources(for: id) }
        await authority.capture.waitUntilHeld()

        let a1 = StreamResolutionAuthority(scope: a0.scope, generation: 1)
        await authority.set(a1)
        await resolver.retire(StreamScopeRetirement(authority: a0, purgeSettled: false))
        await authority.capture.release()

        guard case .cancelled = await old.value else {
            Issue.record("the old key must stay retired after the dictionary sweep has completed"); return
        }
        #expect(inner.calls == 0, "a stale key starts no provider fan-out after retirement")
        guard case .noSources = await resolver.resolveSources(for: id) else {
            Issue.record("the replacement authority should resolve normally"); return
        }
        #expect(inner.calls == 1)
    }

    @Test("an add-on key resuming after invalidation cannot admit old work")
    func test_invalidationBeforeFlightAdmission() async {
        let source = HeldValue("old")
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 90, sourceAuthority: { await source.get() })
        let id = MediaIdentifier(206, .movie)
        let old = Task { await resolver.resolveSources(for: id) }
        await source.capture.waitUntilHeld()

        await source.set("new")
        await resolver.invalidateAll()
        await source.capture.release()

        guard case .cancelled = await old.value else {
            Issue.record("the invalidated key must not install work after the sweep"); return
        }
        #expect(inner.calls == 0)
        guard case .noSources = await resolver.resolveSources(for: id) else {
            Issue.record("the new add-on authority should resolve normally"); return
        }
        #expect(inner.calls == 1)
    }

    @Test("add-on invalidation wakes waiters and ignored old work cannot replace the new authority's answer")
    func test_addonInvalidationRacingIgnoredCancellation() async {
        let inner = HeldSequenceSources()
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(204, .movie)
        let old = Task { await resolver.resolveSources(for: id) }
        await inner.first.waitUntilHeld()

        await resolver.invalidateAll()
        guard case .cancelled = await old.value else {
            Issue.record("invalidated work must not publish a source verdict"); return
        }
        guard case .streams(let replacement, _) = await resolver.resolveSources(for: id) else {
            Issue.record("the replacement add-on authority should resolve without waiting for old work"); return
        }
        #expect(replacement.map(\.stream.id) == ["new"])
        await inner.first.release()
        await Task.yield()
        guard case .streams(let cached, _) = await resolver.resolveSources(for: id) else {
            Issue.record("the new authority's answer should stay cached"); return
        }
        #expect(cached.map(\.stream.id) == ["new"])
        #expect(await inner.calls == 2)
    }

    @Test("persistent retirement retains a settled warm answer; disposal or deletion purges it")
    func test_settledRetentionPolicy() async {
        let scope = StreamResolutionScope(profileID: "persistent", preferredAudioLanguage: nil)
        let a0 = StreamResolutionAuthority(scope: scope, generation: 0)
        let authority = AuthorityBox(a0)
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 90, resolutionAuthority: { await authority.get() })
        let id = MediaIdentifier(203, .movie)

        _ = await resolver.resolveSources(for: id)
        let a1 = StreamResolutionAuthority(scope: scope, generation: 1)
        await authority.set(a1)
        await resolver.retire(StreamScopeRetirement(authority: a0, purgeSettled: false))
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 1, "ordinary persistent replacement may reuse its settled in-memory answer")

        let a2 = StreamResolutionAuthority(scope: scope, generation: 2)
        await authority.set(a2)
        await resolver.retire(StreamScopeRetirement(authority: a1, purgeSettled: true))
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 2, "Visitor disposal/profile deletion must purge the identity's settled answers")
    }

    @Test("inactive-profile purge cancels every older generation and fences its ignored late answer")
    func test_inactiveProfilePurgeCancelsOlderGeneration() async {
        let a0 = StreamResolutionAuthority(
            scope: StreamResolutionScope(profileID: "deleted-A", preferredAudioLanguage: nil), generation: 0)
        let authority = AuthorityBox(a0)
        let inner = HeldSequenceSources()
        let resolver = StreamResolver(inner: inner, ttl: 90, resolutionAuthority: { await authority.get() })
        let id = MediaIdentifier(207, .movie)
        let old = Task { await resolver.resolveSources(for: id) }
        await inner.first.waitUntilHeld()

        // This is the production inactive-deletion shape: ActiveStreamProfile is on B/generation 1 and can name
        // deleted A, but no longer retains A's exact old generation.
        let b1 = StreamResolutionAuthority(
            scope: StreamResolutionScope(profileID: "B", preferredAudioLanguage: nil), generation: 1)
        await authority.set(b1)
        let inactivePurge = StreamScopeRetirement(
            authority: StreamResolutionAuthority(scope: a0.scope, generation: b1.generation), purgeSettled: true)
        await resolver.retire(inactivePurge)
        guard case .cancelled = await old.value else {
            Issue.record("privacy purge must wake the deleted profile's older-generation waiter"); return
        }

        let replacement = StreamResolutionAuthority(scope: a0.scope, generation: 2)
        await authority.set(replacement)
        guard case .streams(let current, _) = await resolver.resolveSources(for: id) else {
            Issue.record("a later distinct generation should resolve without the deleted flight"); return
        }
        #expect(current.map(\.stream.id) == ["new"])
        await inner.first.release() // old transport deliberately ignored its earlier cancellation
        await Task.yield()
        guard case .streams(let cached, _) = await resolver.resolveSources(for: id) else {
            Issue.record("the ignored deleted-profile answer must not refill the cache"); return
        }
        #expect(cached.map(\.stream.id) == ["new"])
        #expect(await inner.calls == 2)
    }

    /// An inner provider whose answer changes once a release turns up, and which counts plain and fresh asks apart.
    final class ReleasingSources: SourcesProviding, @unchecked Sendable {
        nonisolated(unsafe) var plain = 0
        nonisolated(unsafe) var fresh = 0
        nonisolated(unsafe) var out = false
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution { plain += 1; return answer }
        func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
            plain += 1; return answer
        }
        func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution {
            fresh += 1; return answer
        }
        private var answer: SourcesResolution {
            guard out else { return .noSources }
            let stream = AddonStream(id: "s", url: URL(string: "https://x/s")!, title: "S02E01", behaviorHints: .none)
            return .streams([RankedStream(stream: stream, metadata: StreamMetadata())])
        }
    }

    @Test("a recheck asks past a cached empty, and its answer is what the next plain ask gets")
    func test_recheckBypassesAndReplacesTheCache() async {
        let inner = ReleasingSources()
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(9, .tv)
        guard case .noSources = await resolver.resolveSources(for: id, season: 2, episode: 1) else {
            Issue.record("first answer should be empty"); return
        }
        inner.out = true
        // A plain ask inside the TTL still gets the cached empty…
        guard case .noSources = await resolver.resolveSources(for: id, season: 2, episode: 1) else {
            Issue.record("a plain ask must use the cache"); return
        }
        #expect(inner.plain == 1)
        // …a recheck goes to the provider's fresh path regardless…
        guard case .streams(let found, _) = await resolver.recheckSources(for: id, season: 2, episode: 1) else {
            Issue.record("recheck should find the release"); return
        }
        #expect(found.count == 1 && inner.fresh == 1)
        // …and replaces the cached answer, without asking again.
        guard case .streams = await resolver.resolveSources(for: id, season: 2, episode: 1) else {
            Issue.record("the recheck's answer should be cached"); return
        }
        #expect(inner.plain == 1)
    }

    final class LimitedSources: SourcesProviding, @unchecked Sendable {
        nonisolated(unsafe) var plain = 0
        nonisolated(unsafe) var fresh = 0
        let previous: SourcesResolution
        init(previous: SourcesResolution) { self.previous = previous }
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution { plain += 1; return previous }
        func resolveSources(for id: MediaIdentifier, season: Int, episode: Int) async -> SourcesResolution {
            plain += 1; return previous
        }
        func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution {
            fresh += 1; return .refreshLimited
        }
    }

    @Test(arguments: [false, true])
    func test_limitedRecheckRetainsPriorCachedList(nonempty: Bool) async {
        let stream = AddonStream(
            id: "old", url: URL(string: "https://x/old")!, title: "Old result", behaviorHints: .none
        )
        let previous: SourcesResolution = nonempty
            ? .streams([RankedStream(stream: stream, metadata: StreamMetadata())]) : .noSources
        let inner = LimitedSources(previous: previous)
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(11, .tv)

        _ = await resolver.resolveSources(for: id, season: 2, episode: 1)
        guard case .refreshLimited = await resolver.recheckSources(for: id, season: 2, episode: 1) else {
            Issue.record("the real coalescer must propagate the refused refresh"); return
        }
        let retained = await resolver.resolveSources(for: id, season: 2, episode: 1)

        if nonempty {
            guard case .streams(let streams, _) = retained else {
                Issue.record("the prior nonempty list was dropped"); return
            }
            #expect(streams.map(\.stream.id) == ["old"])
        } else if case .noSources = retained {
            // Expected: the stale empty remains only as the previous screen state, not a new fresh verdict.
        } else {
            Issue.record("the prior empty list was replaced")
        }
        #expect(inner.plain == 1)
        #expect(inner.fresh == 1)
    }

    @Test("a provider without a fresh path resolves again on a recheck, and that answer is cached")
    func test_recheckDefaultResolvesAgain() async {
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(10, .movie)
        _ = await resolver.resolveSources(for: id)
        _ = await resolver.recheckSources(for: id, season: nil, episode: nil)   // default: resolves again
        #expect(inner.calls == 2)
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 2, "a settled recheck is cached")
    }

    @Test("availability + sources + resolveSources all share ONE resolve (the funnel)")
    func test_funnelShared() async {
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(2, .movie)
        let avail = await resolver.availability(for: id)   // the poster probe
        _ = await resolver.resolveSources(for: id)         // the Sources screen
        _ = await resolver.sources(for: id)                // Play
        #expect(inner.calls == 1)                          // only the first fanned out
        #expect(avail == .unavailable)                     // .noSources → unavailable
    }

    @Test("a transient outcome is NOT cached — it re-resolves so a blip can't pin 'no sources'")
    func test_transientNotCached() async {
        let inner = CountingSources(.unreachable)
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(3, .movie)
        _ = await resolver.resolveSources(for: id)
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 2)
    }

    @Test("a lapsed TTL re-resolves")
    func test_ttlExpiry() async {
        nonisolated(unsafe) var t = Date(timeIntervalSince1970: 0)
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 60, now: { t })
        let id = MediaIdentifier(4, .movie)
        _ = await resolver.resolveSources(for: id)
        t = t.addingTimeInterval(61)                       // past the window
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 2)
    }

    @Test("invalidateAll drops the cache")
    func test_invalidate() async {
        let inner = CountingSources(.noSources)
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(5, .movie)
        _ = await resolver.resolveSources(for: id)
        await resolver.invalidateAll()
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 2)
    }

    @Test("add-on replacement owns a held recheck and the new authority retries immediately")
    func test_recheckAuthorityReplacement() async {
        let authority = ScopeBox(StreamResolutionScope(profileID: "A", preferredAudioLanguage: nil))
        let inner = HeldRecheckSources()
        let resolver = StreamResolver(inner: inner, ttl: 90, sourceAuthority: {
            await authority.get().profileID
        })
        let id = MediaIdentifier(101, .tv)

        let old = Task { await resolver.recheckSources(for: id, season: 1, episode: 1) }
        await inner.first.waitUntilHeld()
        await authority.set(StreamResolutionScope(profileID: "B", preferredAudioLanguage: nil))
        await resolver.invalidateAll()

        let replacement = await resolver.recheckSources(for: id, season: 1, episode: 1)
        guard case .streams(let b, _) = replacement else {
            Issue.record("the replacement authority should resolve immediately"); return
        }
        #expect(b.map(\.stream.id) == ["B"])
        await inner.first.release()
        guard case .cancelled = await old.value else {
            Issue.record("the retired recheck must not invent a source verdict or failure"); return
        }

        guard case .streams(let cached, _) = await resolver.resolveSources(for: id, season: 1, episode: 1) else {
            Issue.record("B's fresh answer should warm B's viewer cache"); return
        }
        #expect(cached.map(\.stream.id) == ["B"])
        #expect(inner.fresh == 2 && inner.plain == 0,
                "one source request per authority; old A cannot overwrite B's cache")
    }

    @Test("Owner's cached language order never crosses into Kid")
    func test_profileAndLanguageScope() async {
        let scope = ScopeBox(StreamResolutionScope(profileID: "owner", preferredAudioLanguage: "en"))
        let inner = LanguageSources(preferred: { await scope.get().preferredAudioLanguage })
        let resolver = StreamResolver(inner: inner, ttl: 90, resolutionScope: { await scope.get() })
        let id = MediaIdentifier(6, .movie)

        let owner = await resolver.sources(for: id)
        #expect(owner.map(\.stream.title) == ["English", "Finnish"])
        _ = await resolver.sources(for: id)
        #expect(inner.calls == 1, "Owner repeats should still use the warm cache")

        await scope.set(StreamResolutionScope(profileID: "kid", preferredAudioLanguage: "fi"))
        let kid = await resolver.sources(for: id)
        #expect(kid.map(\.stream.title) == ["Finnish", "English"])
        #expect(inner.calls == 2, "Kid must resolve under a new key rather than reuse Owner ordering")
    }

    /// Records whether each scoped resolve asked for an early answer.
    private final class EarlyRecordingSources: ProfileScopedSourcesProviding, @unchecked Sendable {
        nonisolated(unsafe) var asked: [Bool] = []
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier, scope: StreamResolutionScope) async -> SourcesResolution {
            asked.append(scope.earlyAnswer); return .noSources
        }
        func resolveSources(for id: MediaIdentifier, season: Int, episode: Int,
                            scope: StreamResolutionScope) async -> SourcesResolution {
            asked.append(scope.earlyAnswer); return .noSources
        }
    }

    @Test("a viewer's list may be answered early; a decision's list waits for all, and never reuses the viewer's")
    func test_viewerAndDecisionListsAreKeptApart() async {
        let inner = EarlyRecordingSources()
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(7, .tv)
        _ = await resolver.resolveSources(for: id, season: 1, episode: 2)           // the Sources screen
        _ = await resolver.sources(for: id, season: 1, episode: 2)                  // Play: the same warm list
        #expect(inner.asked == [true])
        _ = await resolver.resolveSourcesWaitingForAll(for: id, season: 1, episode: 2)   // the download queue
        #expect(inner.asked == [true, false], "the queue never gets the viewer's early list")
        _ = await resolver.resolveSourcesWaitingForAll(for: id, season: 1, episode: 2)
        #expect(inner.asked == [true, false], "and has a warm list of its own")
    }
}

@MainActor
@Suite("tvOS new-episode source authority", .serialized)
struct TVNewEpisodeSourceAuthorityTests {
    private final class Count: Sendable {
        private let value = Mutex(0)
        func increment() { value.withLock { $0 += 1 } }
        var current: Int { value.withLock { $0 } }
    }

    private actor FirstRequestGate {
        private var held = false
        private var released = false
        private var blocker: CheckedContinuation<Void, Never>?

        func hold() async {
            guard !released else { return }
            held = true
            await withCheckedContinuation { blocker = $0 }
        }

        func waitUntilHeld() async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while !held, clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return held
        }

        func release() {
            released = true
            blocker?.resume()
            blocker = nil
        }
    }

    private actor SequencedSources: SourcesProviding {
        enum Answer: Sendable { case found(String), empty }

        private let answers: [Answer]
        private let holdFirst: Bool
        let gate = FirstRequestGate()
        private(set) var requests = 0

        init(_ answers: [Answer], holdFirst: Bool = false) {
            self.answers = answers
            self.holdFirst = holdFirst
        }

        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func recheckSources(for id: MediaIdentifier, season: Int?, episode: Int?) async -> SourcesResolution {
            let index = requests
            requests += 1
            if holdFirst, index == 0 { await gate.hold() }
            switch answers[min(index, answers.count - 1)] {
            case .empty: return .noSources
            case .found(let name):
                return .streams([RankedStream(
                    stream: AddonStream(id: name, url: URL(string: "https://streams.example/\(name)")!,
                                        title: name, behaviorHints: .none),
                    metadata: StreamMetadata()
                )])
            }
        }
    }

    private struct AiringHTTP: HTTPClient {
        let body: Data
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url ?? URL(string: "https://atlas.example")!
            return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                          headerFields: ["Content-Type": "application/json",
                                                         "Cache-Control": "max-age=3600"])!)
        }
    }

    private struct Rig {
        let model: AppModel
        let sources: SequencedSources
        let sourceWrites: Count
        let topShelfWrites: Count
        let topShelfGate: FirstRequestGate
        let rootDirectory: URL
        let topShelfDirectory: URL
        let suite: String

        func clean() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: rootDirectory)
        }
    }

    private func makeRig(_ answers: [SequencedSources.Answer], holdFirst: Bool = false,
                         holdTopShelf: Bool = false) async throws -> Rig {
        let sources = SequencedSources(answers, holdFirst: holdFirst)
        let sourceWrites = Count(), topShelfWrites = Count()
        let topShelfGate = FirstRequestGate()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-tv-new-episodes-\(UUID().uuidString)", isDirectory: true)
        let topShelfDirectory = root.appendingPathComponent("top-shelf", isDirectory: true)
        let availabilityDirectory = root.appendingPathComponent("availability", isDirectory: true)
        try FileManager.default.createDirectory(at: topShelfDirectory, withIntermediateDirectories: true)
        let writer = TopShelfSnapshotWriter(container: topShelfDirectory, didCommit: { topShelfWrites.increment() })
        let topShelf = TopShelfSnapshotStore(writer: writer)
        let suite = "den.tests.tvNewEpisodeAuthority.\(UUID().uuidString)"
        let due = TMDBDate.parse(TMDBDate.day(Date().addingTimeInterval(-86_400)))!
        let answer = SeriesAiring(
            status: .running, service: "Test",
            next: nil,
            previous: .init(season: 1, episode: 1, name: "Pilot", date: due),
            seasonPremiere: .init(season: 1, date: due)
        )
        let airing = AiringClient(
            http: AiringHTTP(body: try JSONEncoder().encode(answer)),
            base: { URL(string: "https://atlas.example/config") }
        )
        let graph = AppModelNewEpisodeTesting(
            sources: sources, airing: airing,
            availabilityCache: DiskCacheStore(directory: availabilityDirectory),
            topShelf: topShelf, monitorSuiteName: suite,
            monitorDidWrite: { sourceWrites.increment() },
            topShelfBeforeCommit: { if holdTopShelf { await topShelfGate.hold() } }
        )
        let model = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]), newEpisodeTesting: graph)
        let mockShow = MediaItem(identifier: MediaIdentifier(101, .tv), title: "Mock Show", overview: "",
                                 posterPath: "/mock.jpg", backdropPath: "/mock-backdrop.jpg",
                                 voteAverage: 8, releaseDate: nil)
        await model.library.addToWatchlist(mockShow)
        // Keep the real Continue projection on S1E1 but make it unstarted, so the production monitor reaches the
        // source decision instead of correctly skipping the UI fixture's default 45%-started episode. Below the row's
        // resume floor rather than 0: a 0 row is an un-watch, which takes the episode off the row altogether.
        model.episodeProgress.record(series: MediaIdentifier(101, .tv), season: 1, episode: 1, fraction: 0.01,
                                     seriesItem: mockShow, episodeStillPath: "/still.jpg")
        model.addonStore.replaceAll([])
        _ = await model.watchedProjection.continueItems(mediaType: .tv)
        return Rig(model: model, sources: sources, sourceWrites: sourceWrites,
                   topShelfWrites: topShelfWrites, topShelfGate: topShelfGate, rootDirectory: root,
                   topShelfDirectory: topShelfDirectory, suite: suite)
    }

    private func hasNewEpisode(_ rig: Rig) -> Bool {
        TopShelfSnapshotReader.load(from: rig.topShelfDirectory)?
            .sections.flatMap(\.items).contains { $0.id == "new-tv-101" } == true
    }

    private func topShelfIDs(_ rig: Rig) -> [String] {
        TopShelfSnapshotReader.load(from: rig.topShelfDirectory)?.sections.flatMap(\.items).map(\.id) ?? []
    }

    private func waitForTopShelfSnapshot(_ rig: Rig) async -> TopShelfSnapshot? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if let snapshot = TopShelfSnapshotReader.load(from: rig.topShelfDirectory) { return snapshot }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return TopShelfSnapshotReader.load(from: rig.topShelfDirectory)
    }

    @Test("held A cannot publish after same-profile add-on replacement; B retries immediately",
          .timeLimit(.minutes(1)))
    func heldReplacement() async throws {
        let addonA = URL(string: "https://a.example/manifest.json")!
        let addonB = URL(string: "https://b.example/manifest.json")!
        let episode = EpisodeCoord(season: 1, episode: 1)

        let held = try await makeRig([.found("A"), .empty], holdFirst: true)
        defer { held.clean() }
        held.model.addonStore.replaceAll([addonA])
        let old = Task { await held.model.checkNewEpisodes() }
        guard await held.sources.gate.waitUntilHeld() else {
            Issue.record("fixture never reached the held A source request")
            return
        }
        held.model.addonStore.replaceAll([addonB])
        await held.model.checkNewEpisodes()

        #expect(await held.sources.requests == 2, "B retries immediately while A's transport is still held")
        #expect(held.sourceWrites.current == 1, "only B's confirmed-empty throttle is written")
        #expect(held.model.newEpisodes.isEmpty)
        #expect(held.model.availability.cachedVerdict(MediaIdentifier(101, .tv), episode: episode) == nil)
        #expect(!hasNewEpisode(held))
        let topWritesAfterB = held.topShelfWrites.current

        await held.sources.gate.release()
        await old.value
        #expect(held.sourceWrites.current == 1, "late A performs zero monitor writes")
        #expect(held.model.newEpisodes.isEmpty, "late A cannot heal the Home row")
        #expect(held.model.availability.cachedVerdict(MediaIdentifier(101, .tv), episode: episode) == nil,
                "late A cannot heal availability in B's scope")
        #expect(!hasNewEpisode(held), "late A cannot publish a Top Shelf new-episode item")
        #expect(held.topShelfWrites.current == topWritesAfterB, "late A performs no Top Shelf write")
    }

    @Test("A's confirmed-empty throttle does not suppress B", .timeLimit(.minutes(1)))
    func negativeThrottleIsAuthorityScoped() async throws {
        let addonA = URL(string: "https://a.example/manifest.json")!
        let addonB = URL(string: "https://b.example/manifest.json")!
        let episode = EpisodeCoord(season: 1, episode: 1)
        let throttled = try await makeRig([.empty, .found("B")])
        defer { throttled.clean() }
        throttled.model.addonStore.replaceAll([addonA])
        await throttled.model.checkNewEpisodes()
        #expect(await throttled.sources.requests == 1 && throttled.sourceWrites.current == 1)
        throttled.model.addonStore.replaceAll([addonB])
        await throttled.model.checkNewEpisodes()
        #expect(await throttled.sources.requests == 2,
                "A's confirmed-empty 30-minute throttle must not suppress B")
        #expect(throttled.sourceWrites.current == 2)
        #expect(throttled.model.newEpisodes.map(\.code) == ["S1E1"])
        #expect(throttled.model.availability.cachedVerdict(MediaIdentifier(101, .tv), episode: episode) == true)
        let projectedNewIDs = TopShelfSnapshotStore.newEpisodeItems(throttled.model).map(\.id)
        #expect(projectedNewIDs == ["new-tv-101"])
        #expect(hasNewEpisode(throttled), "B publishes its found episode to Top Shelf")

        await throttled.model.checkNewEpisodes()
        #expect(await throttled.sources.requests == 2 && throttled.sourceWrites.current == 2,
                "an unchanged authority reuses the found mark without another source request or write")
    }

    @Test("rapid provider replacement coalesces a source-free current Top Shelf pass",
          .timeLimit(.minutes(1)))
    func providerReplacementClearsPublishedSelection() async throws {
        let addonA = URL(string: "https://a.example/manifest.json")!
        let addonB = URL(string: "https://b.example/manifest.json")!
        let addonC = URL(string: "https://c.example/manifest.json")!
        let rig = try await makeRig([.found("A")])
        defer { rig.clean() }
        rig.model.addonStore.replaceAll([addonA])
        await rig.model.checkNewEpisodes()
        #expect(rig.model.newEpisodes.map(\.code) == ["S1E1"] && hasNewEpisode(rig))
        let requestsBeforeReplacement = await rig.sources.requests
        let writesBeforeReplacement = rig.topShelfWrites.current

        rig.model.addonStore.replaceAll([addonB])
        rig.model.addonStore.replaceAll([addonC])
        #expect(rig.model.newEpisodes.isEmpty)
        #expect(TopShelfSnapshotReader.load(from: rig.topShelfDirectory) == nil)
        let rebuilt = await waitForTopShelfSnapshot(rig)

        #expect(rebuilt != nil, "the AddonStore production callback republishes instead of waiting for the poll")
        #expect(rig.topShelfWrites.current == writesBeforeReplacement + 1,
                "the named profile task coalesces rapid B/C replacement into the current C-authority build")
        #expect(await rig.sources.requests == requestsBeforeReplacement,
                "provider-change publication uses current projections without a source/network scan")
        #expect(!hasNewEpisode(rig), "the B-authority rebuild cannot bless A's selection")
        #expect(topShelfIDs(rig).allSatisfy { !$0.hasPrefix("new-") })
    }

    @Test("source replacement held inside Top Shelf beforeCommit rejects the staged snapshot",
          .timeLimit(.minutes(1)))
    func topShelfCommitBoundaryIsAuthorityFenced() async throws {
        let addonA = URL(string: "https://a.example/manifest.json")!
        let addonB = URL(string: "https://b.example/manifest.json")!
        let commitHeld = try await makeRig([.found("staged-A")], holdTopShelf: true)
        defer { commitHeld.clean() }
        commitHeld.model.addonStore.replaceAll([addonA])
        let staged = Task { await commitHeld.model.checkNewEpisodes() }
        guard await commitHeld.topShelfGate.waitUntilHeld() else {
            Issue.record("fixture never reached Top Shelf beforeCommit")
            return
        }
        commitHeld.model.addonStore.replaceAll([addonB])
        await commitHeld.topShelfGate.release()
        await staged.value
        let rebuilt = await waitForTopShelfSnapshot(commitHeld)
        #expect(await commitHeld.sources.requests == 1 && commitHeld.sourceWrites.current == 1,
                "A legitimately resolves and writes its A monitor before the durable publication boundary")
        #expect(rebuilt != nil && commitHeld.topShelfWrites.current >= 1,
                "the replacement callback restores a current snapshot after revoking A")
        #expect(!hasNewEpisode(commitHeld) && topShelfIDs(commitHeld).allSatisfy { !$0.hasPrefix("new-") },
                "authority replacement inside beforeCommit never leaves the staged A selection published")
    }

    @Test("library revision change inside Top Shelf beforeCommit revokes the staged snapshot",
          .timeLimit(.minutes(1)))
    func topShelfCommitBoundaryIsRevisionFenced() async throws {
        let addon = URL(string: "https://a.example/manifest.json")!
        let commitHeld = try await makeRig([.found("staged")], holdTopShelf: true)
        defer { commitHeld.clean() }
        commitHeld.model.addonStore.replaceAll([addon])
        let staged = Task { await commitHeld.model.checkNewEpisodes() }
        guard await commitHeld.topShelfGate.waitUntilHeld() else {
            Issue.record("fixture never reached Top Shelf beforeCommit")
            return
        }
        let writesBeforeStagedCommit = commitHeld.topShelfWrites.current
        let added = MediaItem(identifier: MediaIdentifier(202, .movie), title: "Current library title", overview: "",
                              posterPath: "/current.jpg", backdropPath: "/current-backdrop.jpg",
                              voteAverage: 8, releaseDate: nil)
        await commitHeld.model.library.addToWatchlist(added)
        await commitHeld.topShelfGate.release()
        await staged.value

        #expect(commitHeld.topShelfWrites.current == writesBeforeStagedCommit + 1,
                "the revision moves after staging, so the completed replace is detected after detached I/O")
        #expect(TopShelfSnapshotReader.load(from: commitHeld.topShelfDirectory) == nil,
                "the stale staged artifact is revoked before the publication pass returns")

        await commitHeld.model.publishCurrentTopShelf()
        let ids = topShelfIDs(commitHeld)
        #expect(commitHeld.topShelfWrites.current == writesBeforeStagedCommit + 2)
        #expect(ids.contains("new-tv-101") && ids.contains("watchlist-movie-202"),
                "the next current-state pass restores the new episode and changed library")
    }
}
