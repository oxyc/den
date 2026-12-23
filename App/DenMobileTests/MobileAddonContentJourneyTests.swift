@testable import Den
import DenKit
import Foundation
import Testing

@Suite("Mobile addon content fixture journey")
@MainActor
struct MobileAddonContentJourneyTests {
    @Test("standard HTTPS-stream non-TMDB fixture completes browse, detail, playback, and state journey on iOS")
    func completeMobileAddonFixtureJourney() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080/den/cfg1"))
        let authority = "addon:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let http = MobileAddonFixtureHTTP(authority: authority)
        let backend = MobileAddonFixtureBackend()
        let coordinator = MobileNativePlaybackCoordinator(
            backendFactory: { MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }) }
        )
        let state = MobileAppState(secure: InMemorySecureStore(), testingLibrarySeed: [])
        let library = try #require(state.library)
        let context = MobileContentContext(state: state, library: library)

        await state.addonRead.refresh(
            state: state, library: library, http: http, basesOverride: [baseURL], locale: "en-US"
        )
        #expect(state.addonRead.shelves.count == 1)
        let item = try #require(state.addonRead.shelves.first?.items.first)
        #expect(item.identity == AddonContentIdentity(namespace: authority, type: "series", id: "mobile-show"))

        let projection = state.addonRead.projectionContext(for: state, library: library, locale: "en-US")
        let metadata = try await state.addonRead.fetchMetadata(
            baseURL: baseURL, identity: item.identity, context: projection, http: http
        )
        let video = try #require(metadata.orderedVideos().first)
        #expect(video.identity.id == "mobile-show:orig-video-1")

        let store = state.addonRead.stateStore(for: state, library: library)
        store.setSaved(item.identity, saved: true)
        #expect(store.isSaved(item.identity))

        let (answer, subtitles) = await state.addonRead.fetchPlayback(
            baseURL: baseURL, video: video, context: projection, http: http
        )
        let resolvedAnswer = try #require(answer)
        #expect(subtitles.map(\.language) == ["es"])

        let started = coordinator.beginAddon(
            baseURL: baseURL, metadata: metadata, video: video, answer: resolvedAnswer,
            subtitles: subtitles, state: state, library: library, context: context,
            http: http, locale: "en-US"
        )
        #expect(started)
        let session = try #require(coordinator.player)
        defer { session.stopWithoutSaving() }

        let playing = await waitUntil { backend.state == .playing }
        #expect(playing)
        // Session preserves /read/subtitles with MobileSubtitleCapability-compatible IDs and loads cues.
        #expect(session.externalSubtitles.map(\.language) == ["es"])
        let externalSub = try #require(session.externalSubtitles.first)
        session.selectExternalSubtitle(externalSub)
        let loadedSub = await waitUntil { session.selectedExternalSubtitleID == externalSub.id }
        #expect(loadedSub)
        #expect(session.subtitleLoadError == nil)
        // Non-TMDB playback does not invent a TMDB library record.
        #expect(library.record(MediaIdentifier(0, .movie)) == nil)
        #expect(library.watchlist.isEmpty)
    }

    @Test("Kid profile fails closed on missing maturity metadata on iOS")
    func kidProfileFailsClosedOnMissingMaturity() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080/den/cfg1"))
        let authority = "addon:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let http = MobileAddonFixtureHTTP(authority: authority)
        let state = MobileAppState(secure: InMemorySecureStore(), testingLibrarySeed: [])
        let kidContext = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "kid-1",
            contentPolicy: .init(maximumAge: 10, unknownRatings: .block, revision: "ios-kid")
        )
        let unratedID = AddonContentIdentity(namespace: authority, type: "series", id: "mobile-show")
        await #expect(throws: HearthReadClientError.blockedByPolicy) {
            _ = try await state.addonRead.fetchMetadata(
                baseURL: baseURL, identity: unratedID, context: kidContext, http: http
            )
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

private final class MobileAddonFixtureHTTP: HTTPClient, @unchecked Sendable {
    let responses: [String: String]

    init(authority: String) {
        responses = [
            "/den/cfg1/read/addons": #"""
            {"addons":[{"authority":"\#(authority)","manifestId":"org.fixture.ios","manifestVersion":"1.0.0",
            "name":"Mobile Fixture","catalogs":[{"type":"series","id":"main","name":"Main",
            "extras":[{"name":"search","required":false},{"name":"skip","required":false}]}],
            "resources":[{"name":"catalog","types":["series"],"idPrefixes":["mobile-"],"support":"tested"}]}]}
            """#,
            "/den/cfg1/read/catalog": #"""
            {"items":[{"identity":{"namespace":"\#(authority)","type":"series","id":"mobile-show"},
            "name":"Mobile Show","external":[],"minimumAge":null}]}
            """#,
            "/den/cfg1/read/metadata": #"""
            {"identity":{"namespace":"\#(authority)","type":"series","id":"mobile-show"},
            "name":"Mobile Show","external":[],"minimumAge":null,
            "videos":[{"identity":{"content":{"namespace":"\#(authority)","type":"series","id":"mobile-show"},
            "id":"mobile-show:orig-video-1"},"title":"Pilot","season":1,"episode":1}]}
            """#,
            "/den/cfg1/read/sources": #"""
            {"contentRef":"cref-mobile-1","externalActions":[],
            "sources":[{"sourceOptionId":"opt-mobile-https","readiness":"ready","actions":["play"],
            "name":"Direct HTTPS","media":{"container":"mp4","sizeBytes":120000000}}]}
            """#,
            "/den/cfg1/read/subtitles": #"""
            {"tracks":[{"id":"sub-es","language":"es","label":"Spanish",
            "delivery":{"url":"https://fixture.example/es.srt"}}]}
            """#,
            "/es.srt": "1\n00:00:01,000 --> 00:00:05,000\nHola mundo\n",
            "/den/cfg1/playback/capabilities": #"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#,
            "/den/cfg1/playback/sessions": #"""
            {"allowedActions":["close"],"availability":"ready",
            "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/pilot.mp4"},
            "sessionId":"sess-mobile-1","v":1}
            """#,
            "/den/cfg1/playback/sessions/sess-mobile-1/close": #"{"closed":true,"sessionId":"sess-mobile-1","v":1}"#,
        ]
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let json = responses[url.path] ?? "{}"
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (Data(json.utf8), response)
    }
}

@MainActor
private final class MobileAddonFixtureBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    private(set) var state = MobilePlaybackState.idle
    private var continuation: AsyncStream<MobilePlaybackProgress>.Continuation?
    let audioTracks: [MediaTrack] = []
    let subtitleTracks: [MediaTrack] = []

    func progress() -> AsyncStream<MobilePlaybackProgress> {
        AsyncStream { continuation in
            self.continuation = continuation
            continuation.yield(.init(time: 45, duration: 1_200))
        }
    }

    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        state = .loading
        return true
    }

    func play() { state = .playing }
    func pause() { if state != .idle { state = .paused } }
    func stop() {
        state = .idle
        continuation?.finish()
        continuation = nil
    }
    func seek(to time: TimeInterval) async {}
    func selectTrack(_ track: MediaTrack) {}
    func clearSubtitle() {}
}
