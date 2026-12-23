import DenKit
import Foundation
import Testing
@testable import Den

/// Tier-2 subtitle resync (`PlayerView.resyncOutcome`) — the addon's `?resync=` route aligns a
/// subtitle to the stream audio server-side. The previous version routed the sidecar to the resync
/// URL unconditionally and reported success whenever the HTTP call merely didn't *throw* — which is
/// true of a 502, since `HTTPClient.data(for:)` only throws on a network-level failure, never on a
/// bad status code. For Springfloden (tt5194410:1:1), every English candidate reads as "sparse" to
/// den-subtitles' density check (a slow-dialogue show, not a broken file), so any resync of any of
/// them 502'd, the app still swapped the sidecar to that failing URL, and the toast lied anyway.
@MainActor
@Suite("Subtitle resync outcome (Tier 2)")
struct SubtitleResyncTests {
    @Test("every typed refusal maps to a closed diagnostic reason")
    func test_failureDiagnosticIsClosed() {
        #expect(PlayerView.diagnosticResyncFailure(.service) == .serviceRefused)
        #expect(PlayerView.diagnosticResyncFailure(.http(502)) == .http)
        #expect(PlayerView.diagnosticResyncFailure(.network) == .network)
        #expect(PlayerView.diagnosticResyncFailure(.alignment) == .alignment)
        #expect(PlayerView.diagnosticResyncFailure(.serviceUnavailable) == .serviceUnavailable)
    }

    /// Canned HTTP responses keyed by whether the request carries `sparse=1` — pure (no mutable
    /// state), since both the strict and the retried request are each made at most once.
    private struct StubHTTP: HTTPClient {
        let strict: (status: Int, degraded: String?)
        var sparse: (status: Int, degraded: String?)?
        var strictOffsetMS: Double?
        var sparseOffsetMS: Double?

        init(strict: (status: Int, degraded: String?),
             sparse: (status: Int, degraded: String?)? = nil,
             strictOffsetMS: Double? = nil, sparseOffsetMS: Double? = nil) {
            self.strict = strict
            self.sparse = sparse
            self.strictOffsetMS = strictOffsetMS
            self.sparseOffsetMS = sparseOffsetMS
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let isSparseRetry = request.url?.query?.contains("sparse=1") ?? false
            let (status, degraded) = isSparseRetry ? (sparse ?? strict) : strict
            let offsetMS = isSparseRetry ? sparseOffsetMS : strictOffsetMS
            var headers: [String: String] = [:]
            if let degraded { headers["X-Den-Degraded"] = degraded }
            if let offsetMS { headers["X-Den-Subtitle-Offset-Ms"] = String(offsetMS) }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: headers)!
            return (Data(), response)
        }
    }

    private struct ThrowingHTTP: HTTPClient {
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            throw URLError(.notConnectedToInternet)
        }
    }

    private actor RequestRecorder {
        var requests: [URLRequest] = []
        func append(_ request: URLRequest) { requests.append(request) }
    }

    private struct RecordingHTTP: HTTPClient {
        let recorder: RequestRecorder

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            await recorder.append(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: nil)!
            return (Data(), response)
        }
    }

    private func sub(_ id: String = "os-3444233", _ path: String = "3444233.srt") -> PlayerHost.ExternalSub {
        PlayerHost.ExternalSub(id: id, language: "en", url: URL(string: "https://subs.example/subtitle/\(path)")!)
    }
    private let stream = URL(string: "https://scout.example/p/some-ticket")!

    @Test("a clean 2xx syncs on the strict request, no sparse retry spent")
    func test_strictSuccess() async throws {
        let http = StubHTTP(strict: (200, nil), strictOffsetMS: -5_880)
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        guard case .synced(let url, let viaSparse, let offset) = outcome else {
            Issue.record("expected .synced, got \(outcome)"); return
        }
        #expect(!viaSparse)
        #expect(offset == -5.88)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.contains(URLQueryItem(name: "resync", value: stream.absoluteString)))
        #expect(!items.contains { $0.name == "sparse" })
    }

    @Test("a 200 fallback whose alignment failed is not reported as re-synced")
    func test_degradedSuccessIsStillFailure() async {
        let http = StubHTTP(strict: (200, "sync_failed"))
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        #expect(outcome == .failed(.alignment))
    }

    /// The exact Springfloden shape: every English candidate is "sparse" by den-subtitles' own
    /// density check, so the strict resync 502s — and a real reference beats refusing to resync.
    @Test("a reference refused as sparse retries with sparse=1 and syncs — the Springfloden case")
    func test_sparseReferenceRetriesAndSucceeds() async throws {
        let http = StubHTTP(strict: (502, "sparse"), sparse: (200, nil))
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        guard case .synced(let url, let viaSparse, _) = outcome else {
            Issue.record("expected .synced via the sparse retry, got \(outcome)"); return
        }
        #expect(viaSparse)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.contains(URLQueryItem(name: "sparse", value: "1")))
        #expect(items.contains(URLQueryItem(name: "resync", value: stream.absoluteString)),
               "the retry must still carry the resync target, not just sparse=1")
    }

    @Test("a sparse reference that fails even with sparse=1 reports a specific reason, not a bare 'failed'")
    func test_sparseRetryStillFails() async {
        let http = StubHTTP(strict: (502, "sparse"), sparse: (502, "sparse"))
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        #expect(outcome == .failed(.referenceUnavailable))
    }

    @Test("a degraded 200 on the sparse retry is still a failure")
    func test_sparseRetryDegradedFallbackStillFails() async {
        let http = StubHTTP(strict: (502, "sparse"), sparse: (200, "sync_failed"))
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        #expect(outcome == .failed(.referenceUnavailable))
    }

    @Test("a non-sparse refusal fails with its own reason and never spends a sparse retry")
    func test_nonSparseRefusalDoesNotRetry() async {
        // If this silently retried with sparse=1, it would observe the (200) sparse response below and
        // wrongly report success for a failure sparse=1 can't rescue.
        let http = StubHTTP(strict: (503, "service_unavailable"), sparse: (200, nil))
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        #expect(outcome == .failed(.serviceUnavailable))
    }

    @Test("an unknown service token is classified without becoming display copy")
    func test_unknownServiceTokenIsNotPresentation() async {
        let http = StubHTTP(strict: (503, "future_internal_token"))
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        #expect(outcome == .failed(.service))
    }

    @Test("a plain 502 with no degraded tag still reports its status, not a blanket failure")
    func test_untaggedFailureReportsStatus() async {
        let http = StubHTTP(strict: (502, nil))
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: http)
        #expect(outcome == .failed(.http(502)))
    }

    @Test("a network-level failure is reported, never read as success")
    func test_networkFailureIsReported() async {
        let outcome = await PlayerView.resyncOutcome(for: sub(), against: stream, http: ThrowingHTTP())
        #expect(outcome == .failed(.network))
    }

    @Test("the live, single-attempt request outlives den-subtitles' 90-second Tier-2 budget")
    func test_longRunningResyncGetsHeldTimeout() async throws {
        let recorder = RequestRecorder()
        let outcome = await PlayerView.resyncOutcome(
            for: sub(), against: stream, http: RecordingHTTP(recorder: recorder)
        )
        guard case .synced = outcome else { Issue.record("expected .synced, got \(outcome)"); return }
        let requests = await recorder.requests
        let request = try #require(requests.first)
        #expect(request.heldTimeout == 105)
        #expect(request.sendsOnce)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("resync preserves addon query identity while replacing stale operation parameters")
    func test_resyncPreservesAddonQuery() async throws {
        let recorder = RequestRecorder()
        let original = sub(
            "translated",
            "translated.srt?lang=sv&model=fast&resync=old&resync_key=old&resync_audio=99&sparse=1"
        )
        _ = await PlayerView.resyncOutcome(for: original, against: stream,
                                           releaseIdentity: "Series.S01E01.1080p-GROUP.mkv",
                                           audioStreamIndex: 3,
                                           http: RecordingHTTP(recorder: recorder))
        let request = try #require(await recorder.requests.first)
        let items = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.contains(URLQueryItem(name: "lang", value: "sv")))
        #expect(items.contains(URLQueryItem(name: "model", value: "fast")))
        #expect(items.filter { $0.name == "resync" } == [URLQueryItem(name: "resync", value: stream.absoluteString)])
        let key = try #require(items.first { $0.name == "resync_key" }?.value)
        #expect(key.count == 64)
        #expect(key.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(items.filter { $0.name == "resync_audio" } == [URLQueryItem(name: "resync_audio", value: "3")])
        #expect(!items.contains { $0.name == "sparse" })
    }

    @Test("a confirmed resync is restored only for the exact episode, release, and subtitle")
    func test_resyncReceiptRestoresExactPlayback() throws {
        let suite = "SubtitleResyncTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = URL(string: "https://subs.example/install/subtitle/3444233.srt?lang=en")!
        let previouslyRouted = URL(string: original.absoluteString
            + "&resync=https%3A%2F%2Fscout.example%2Fp%2Fold&resync_key=old&sparse=1")!

        SubtitleResyncReceiptStore.remember(contentKey: "tv-42-s1e1", releaseIdentity: "release-a",
                                             subtitleURL: previouslyRouted, offset: -5.88,
                                             viaSparse: true, audioStreamIndex: 3,
                                             defaults: defaults)

        let stream = PlayingStream(url: URL(string: "https://scout.example/p/new-ticket"),
                                   filename: "Series.S01E01.mkv", identity: "release-a")
        let restored = try #require(PlayerView.restoredResync(contentKey: "tv-42-s1e1", stream: stream,
                                                              subtitleURL: original, defaults: defaults))
        #expect(restored.offset == -5.88)
        let items = try #require(URLComponents(url: restored.url,
                                              resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.contains(URLQueryItem(name: "resync", value: stream.url?.absoluteString)))
        #expect(items.contains(URLQueryItem(name: "sparse", value: "1")))
        #expect(items.contains(URLQueryItem(name: "resync_audio", value: "3")))
        #expect(items.first { $0.name == "resync_key" }?.value?.count == 64)

        #expect(PlayerView.restoredResync(contentKey: "tv-42-s1e2", stream: stream,
                                          subtitleURL: original, defaults: defaults) == nil)
        let otherRelease = PlayingStream(url: stream.url, filename: stream.filename, identity: "release-b")
        #expect(PlayerView.restoredResync(contentKey: "tv-42-s1e1", stream: otherRelease,
                                          subtitleURL: original, defaults: defaults) == nil)
        let otherSubtitle = URL(string: "https://subs.example/install/subtitle/999.srt?lang=en")!
        #expect(PlayerView.restoredResync(contentKey: "tv-42-s1e1", stream: stream,
                                          subtitleURL: otherSubtitle, defaults: defaults) == nil)
    }
}
