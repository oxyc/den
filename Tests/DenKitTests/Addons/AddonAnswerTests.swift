import Foundation
import Testing
@testable import DenKit

/// den-scout's `den` object: read when it is there and sound, ignored otherwise, and never at the cost of the
/// streams beside it. Then how several addons' answers combine into one verdict.
@Suite("Stream-list answer kind")
struct AddonAnswerTests {
    private let base = URL(string: "http://192.168.1.10:8080/")!
    private let stream = #"{"url":"https://cdn.example/a.mkv","title":"A"}"#

    private func result(_ body: String) async throws -> AddonStreamsResult {
        let mock = MockHTTPClient()
        mock.on("/stream/", .json(body))
        return try await AddonClient(httpClient: mock, baseURL: base).streamsResult(type: .movie, id: "tt1")
    }

    private func envelope(_ kind: String, v: Int = 1, generatedAt: String = "2026-09-22T14:00:00Z",
                          outcomes: [String] = ["answered"], degraded: String? = nil) -> String {
        let sources = outcomes.map { #"{"id":"x","outcome":"\#($0)","items":0}"# }.joined(separator: ",")
        let reason = degraded.map { #""degraded":"\#($0)","# } ?? ""
        return #"{"v":\#(v),"answerKind":"\#(kind)",\#(reason)"generatedAt":"\#(generatedAt)","#
            + #""coverage":{"complete":false,"sources":[\#(sources)]}}"#
    }

    @Test("a partial answer is read, counting every source the list is short of, as Den Web does")
    func test_partialIsRead() async throws {
        let den = envelope("partial", outcomes: ["answered", "timeout", "unreachable", "refused",
                                                 "skipped_misconfigured", "quarantined", "something-new", "late"])
        let got = try await result(#"{"streams":[\#(stream)],"den":\#(den)}"#)
        #expect(got.streams.count == 1)
        #expect(got.answer?.kind == .partial)
        // An outcome a newer addon adds counts as missing; the two that can never be asked, and late, don't.
        #expect(got.answer?.unansweredSources == 4)
        #expect(got.answer?.lateSources == 1)
        #expect(got.answer?.generatedAt == Date(timeIntervalSince1970: 1_790_085_600))
    }

    @Test("Go's nanosecond and offset timestamps parse")
    func test_goTimestamps() async throws {
        let nano = try await result(#"{"streams":[],"den":\#(envelope("stale", generatedAt: "2026-09-22T14:00:00.123456789Z"))}"#)
        #expect(nano.answer?.kind == .stale)
        let at = try #require(nano.answer?.generatedAt)
        #expect(abs(at.timeIntervalSince1970 - 1_790_085_600) < 1)
        let offset = try await result(#"{"streams":[],"den":\#(envelope("stale", generatedAt: "2026-09-22T11:00:00-03:00"))}"#)
        #expect(offset.answer?.generatedAt == Date(timeIntervalSince1970: 1_790_085_600))
    }

    @Test("no den is no answer")
    func test_absent() async throws {
        let got = try await result(#"{"streams":[\#(stream)]}"#)
        #expect(got.answer == nil)
        #expect(got.streams.count == 1)
    }

    @Test("a malformed den costs the answer, never the streams", arguments: [
        #""den":"live""#,
        #""den":{"v":1,"answerKind":7}"#,
        #""den":{"v":1,"answerKind":"live","coverage":{"sources":"many"}}"#,
        #""den":null"#,
    ])
    func test_malformed(den: String) async throws {
        let got = try await result(#"{"streams":[\#(stream)],\#(den)}"#)
        #expect(got.answer == nil)
        #expect(got.streams.count == 1)
    }

    @Test("an unknown kind or version is no answer")
    func test_unknownKindOrVersion() async throws {
        #expect(try await result(#"{"streams":[],"den":\#(envelope("maybe"))}"#).answer == nil)
        #expect(try await result(#"{"streams":[],"den":\#(envelope("empty", v: 2))}"#).answer == nil)
        // A den without a build time or coverage still says what kind of answer it is.
        let bare = try await result(#"{"streams":[],"den":{"v":1,"answerKind":"unknown"}}"#)
        #expect(bare.answer == AddonAnswer(kind: .unknown, generatedAt: nil, unansweredSources: 0))
    }

    // MARK: - Combining addons

    struct FakeIDSource: ExternalIDSource {
        func externalIDs(_ id: MediaIdentifier) async throws -> ExternalIDs { ExternalIDs(imdb: IMDbID("tt1")) }
    }

    private func addon(_ body: String, host: String) -> AddonClient {
        AddonClient(httpClient: MockHTTPClient().on("/stream/", .json(body)),
                    baseURL: URL(string: "https://\(host).example")!)
    }

    private func outcome(_ bodies: [String]) async -> ResolveOutcome {
        let addons = bodies.enumerated().map { addon($1, host: "a\($0)") }
        return await AddonResolver(addons: addons, idResolver: IDResolver(source: FakeIDSource()))
            .resolveOutcome(MediaIdentifier(550, .movie))
    }

    private func streams(_ den: String?) -> String {
        #"{"streams":[\#(stream)]\#(den.map { ",\"den\":\($0)" } ?? "")}"#
    }

    private func none(_ den: String?) -> String {
        #"{"streams":[]\#(den.map { ",\"den\":\($0)" } ?? "")}"#
    }

    @Test("empty only when every addon that answered says empty or says nothing")
    func test_emptyNeedsEveryone() async {
        #expect(await outcome([none(envelope("empty")), none(nil)]) == .confirmedEmpty)
        #expect(await outcome([none(envelope("empty")), none(envelope("empty"))]) == .confirmedEmpty)
        #expect(await outcome([none(envelope("empty")), none(envelope("unknown", outcomes: ["timeout"]))])
            == .degraded(scope: .source))
    }

    @Test("unknown with no streams anywhere is unanswered, never empty")
    func test_unknownIsNotEmpty() async {
        #expect(await outcome([none(envelope("unknown", outcomes: ["timeout", "refused"]))])
            == .degraded(scope: .source))
        // A stale list that has nothing in it vouches for nothing current.
        #expect(await outcome([none(envelope("stale"))]) == .sourcesUnanswered(0))
    }

    @Test("an addon naming its broken dependency still outranks unknown")
    func test_degradedOutranksUnknown() async {
        let mock = MockHTTPClient().on("/stream/", MockHTTPClient.Stub.json(none(envelope("unknown")))
            .with(headers: ["X-Den-Degraded": "indexers"]))
        let degraded = AddonClient(httpClient: mock, baseURL: URL(string: "https://d.example")!)
        let got = await AddonResolver(addons: [degraded], idResolver: IDResolver(source: FakeIDSource()))
            .resolveOutcome(MediaIdentifier(550, .movie))
        #expect(got == .degraded(scope: .source))
    }

    @Test("any streams win, carrying what the list can't vouch for")
    func test_streamsCarryCaveat() async {
        guard case .streams(let ranked, let caveat) = await outcome([
            streams(envelope("stale", generatedAt: "2026-09-22T14:00:00Z", degraded: "stale_list")),
            none(envelope("unknown", outcomes: ["timeout"])),
            streams(envelope("partial", outcomes: ["timeout", "answered"])),
        ]) else { Issue.record("expected streams"); return }
        #expect(ranked.count == 1)   // the same URL from two addons
        #expect(caveat.staleSince == Date(timeIntervalSince1970: 1_790_085_600))
        // Summed over every addon that answered: sources behind the one that returned nothing make the combined
        // list short too (den-core `source_outcome`).
        #expect(caveat.unansweredSources == 2)
    }

    private func failing(host: String, _ error: URLError.Code) -> AddonClient {
        AddonClient(httpClient: MockHTTPClient().on("/stream/", .failure(URLError(error))),
                    baseURL: URL(string: "https://\(host).example")!)
    }

    private func outcome(_ addons: [AddonClient]) async -> ResolveOutcome {
        await AddonResolver(addons: addons, idResolver: IDResolver(source: FakeIDSource()))
            .resolveOutcome(MediaIdentifier(550, .movie))
    }

    @Test("an addon that errors beside one with releases leaves the list partial, never complete")
    func test_erroredAddonMakesTheListPartial() async {
        guard case .streams(_, let caveat) = await outcome([addon(streams(envelope("live")), host: "a"),
                                                            failing(host: "b", .cannotConnectToHost)])
        else { Issue.record("expected streams"); return }
        #expect(caveat.failedAddons == 1)
        #expect(!caveat.isComplete, "the failed addon may have had the release")
    }

    @Test("an empty that is short of a source, or still waiting on one, is never a confirmed empty")
    func test_shortEmptyIsNotConfirmed() async {
        #expect(await outcome([none(envelope("empty", outcomes: ["timeout"]))]) == .degraded(scope: .source))
        #expect(await outcome([none(envelope("empty", outcomes: ["late"]))]) == .sourcesUnanswered(1))
        #expect(StreamAvailabilityState(await outcome([none(envelope("empty", outcomes: ["late"]))])) == .unknown)
    }

    @Test("our own timeout names the slow addon; a plain error names nothing")
    func test_timeoutAndError() async {
        let slow = failing(host: "slow", .timedOut)
        #expect(await outcome([slow]) == .degraded(scope: .source))
        #expect(await outcome([failing(host: "down", .cannotConnectToHost)]) == .undetermined)
        #expect(await outcome([addon(none(nil), host: "a"), failing(host: "down", .cannotConnectToHost)])
            == .undetermined)
    }

    @Test("a degraded reason this build doesn't know still blocks a confirmed empty")
    func test_unknownReasonBlocksEmpty() async {
        let mock = MockHTTPClient().on("/stream/", MockHTTPClient.Stub.json(none(envelope("empty")))
            .with(headers: ["X-Den-Degraded": "something-new"]))
        let addon = AddonClient(httpClient: mock, baseURL: URL(string: "https://d.example")!)
        #expect(await outcome([addon]) == .degraded(scope: .source))
    }

    @Test("rows on screen stay exactly when den-core retains the prior list")
    func test_keepsPriorListMatchesDenCore() throws {
        let release = AddonStream(id: "0", url: URL(string: "https://cdn.example/a.mkv")!, title: "A",
                                  behaviorHints: .none, serverMetadata: nil)
        func answered(_ streams: [AddonStream] = [], _ kind: AddonAnswer.Kind? = nil, missing: Int = 0,
                      degraded: String? = nil) -> SourceReply {
            .answered(AddonStreamsResult(
                streams: streams, address: "a.example",
                answer: kind.map { AddonAnswer(kind: $0, generatedAt: nil, unansweredSources: missing) },
                degradedReason: degraded))
        }
        let cases: [(SourceVerdict.IMDb, [SourceReply])] = [
            (.resolved, [answered([release], .live)]),
            (.resolved, [answered([], .empty)]),
            (.resolved, [answered([], .unknown, missing: 1)]),
            (.resolved, [answered(degraded: "cache-check")]),
            (.resolved, [answered(degraded: "indexers")]),
            (.resolved, [.timedOut(address: "a.example")]),
            (.resolved, [.errored(address: "a.example")]),
            (.missing, []),
            (.lookupFailed, []),
        ]
        struct Listed: Decodable { let list: String }
        for (imdb, replies) in cases {
            let listed: Listed = try SyncCore.call([
                "op": .string("source_outcome"), "imdb": .string(imdb.rawValue),
                "replies": .array(replies.map(\.wire)), "prior": .object(["count": .number(3)]),
            ])
            let streams = replies.flatMap { reply -> [AddonStream] in
                if case .answered(let result) = reply { return result.streams }
                return []
            }
            let outcome = AddonResolver.outcome(imdb: imdb, replies: replies, streams: streams)
            #expect(outcome.keepsPriorList == (listed.list == "retained"), "\(imdb) → \(outcome)")
        }
    }

    @Test("a live list, or one from an addon that sends no den, has nothing to caveat")
    func test_liveHasNoCaveat() async {
        guard case .streams(_, let caveat) = await outcome([streams(envelope("live")), streams(nil)]) else {
            Issue.record("expected streams"); return
        }
        #expect(caveat == .none)
    }

    @Test("a late source is no failure to tell the viewer of, and keeps the list from being complete")
    func test_lateIsNeitherUnansweredNorComplete() async {
        let early = envelope("partial", outcomes: ["answered", "late"])
        guard case .streams(_, let caveat) = await outcome([streams(early)]) else {
            Issue.record("expected streams"); return
        }
        #expect(caveat.unansweredSources == 0, "nothing failed: the viewer is told nothing")
        #expect(caveat.lateSources == 1)
        #expect(!caveat.isComplete, "a release only the late source has may still exist")
        // With no streams, a late source leaves the empty undecided.
        #expect(await outcome([none(envelope("unknown", outcomes: ["late"]))]) == .sourcesUnanswered(1))
        // And a failure is still a failure beside it.
        guard case .streams(_, let both) = await outcome([streams(envelope("partial",
                                                                          outcomes: ["late", "timeout"]))])
        else { Issue.record("expected streams"); return }
        #expect(both.unansweredSources == 1 && both.lateSources == 1)
    }

    @Test("a complete list is the one with neither a failed nor a late source")
    func test_isComplete() {
        #expect(StreamListCaveat.none.isComplete)
        #expect(!StreamListCaveat(staleSince: nil, unansweredSources: 1).isComplete)
        #expect(!StreamListCaveat(staleSince: nil, unansweredSources: 0, lateSources: 1).isComplete)
        #expect(!StreamListCaveat(staleSince: nil, unansweredSources: 0, failedAddons: 1).isComplete)
    }

    @Test("only an early ask carries the header, and the resolver passes it through")
    func test_earlyAnswerHeader() async throws {
        let mock = MockHTTPClient().on("/stream/", .json(streams(envelope("live"))))
        let client = FreshStreamsTests.hearth(mock, base.absoluteString)
        _ = try await client.streamsResult(type: .movie, id: "tt1")
        _ = try await client.streamsResult(type: .movie, id: "tt1", earlyAnswer: true)
        let asked = mock.allRequests
        #expect(asked[0].value(forHTTPHeaderField: AddonClient.earlyAnswerHeader) == nil)
        #expect(asked[1].value(forHTTPHeaderField: AddonClient.earlyAnswerHeader) == "1")

        let viaResolver = MockHTTPClient().on("/stream/", .json(streams(envelope("live"))))
        let resolver = AddonResolver(addons: [FreshStreamsTests.hearth(viaResolver, base.absoluteString)],
                                     idResolver: IDResolver(source: FakeIDSource()))
        _ = await resolver.resolveOutcome(MediaIdentifier(550, .movie), earlyAnswer: true)
        _ = await resolver.resolveOutcome(MediaIdentifier(550, .movie))
        let sent = viaResolver.allRequests.map { $0.value(forHTTPHeaderField: AddonClient.earlyAnswerHeader) }
        #expect(sent == ["1", nil])
    }

    @Test("an early list, sent no-store, is never the device's copy a plain ask is then served")
    func test_earlyListIsNotKeptOnTheDevice() async throws {
        let early = MockHTTPClient.Stub.json(streams(envelope("partial", outcomes: ["answered", "late"])))
            .with(headers: ["Cache-Control": "no-store"])
        let complete = MockHTTPClient.Stub.json(streams(envelope("live")))
            .with(headers: ["Cache-Control": "private, max-age=300"])
        let mock = MockHTTPClient().onSequence("/stream/", [early, complete])
        let store = DiskCacheStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("den-early-\(UUID().uuidString)"))
        let client = AddonClient(httpClient: CachingHTTPClient(wrapping: mock, store: store, ttl: 60), baseURL: base)
        #expect(try await client.streamsResult(type: .movie, id: "tt1", earlyAnswer: true).answer?.lateSources == 1)
        let plain = try await client.streamsResult(type: .movie, id: "tt1")
        #expect(mock.requestCount == 2, "the plain ask went to the addon")
        #expect(plain.answer?.kind == .live)
    }

    @Test("a list only minutes past its freshness, while scout rebuilds it, gets no age note")
    func test_staleWindowHasNoAgeNote() async {
        guard case .streams(_, let caveat) = await outcome([streams(envelope("stale"))]) else {
            Issue.record("expected streams"); return
        }
        #expect(caveat.staleSince == nil)
    }
}
