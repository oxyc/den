@testable import Den
import DenKit
import Foundation
import Synchronization
import Testing

@Suite("Mobile direct native Hearth delivery")
@MainActor
struct MobileDirectNativeDeliveryTests {
    @Test("direct native Hearth delivery keeps embedded tracks and external subtitles active")
    func directNativeDeliveryPreservesLocalTracksAndExternalSubtitles() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let source = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tmdb:movie:550", sourceOptionID: "opt-direct"
        ))
        let http = DirectNativeMobileHTTP()
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleMobile, interfaceLocale: "en-US", delivery: .lan
        )
        let title = MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Direct Native", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let choice = MobilePlaybackSource(id: "hearth-direct", label: "Direct Source", usesSourcePresentation: true)
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: try #require(URL(string: "https://media.test/id.mkv")),
            title: choice.label, container: .mkv
        )
        let plan = MobilePlaybackPlan(
            choice: choice,
            candidates: [MobilePlaybackPlan.Candidate(stream: candidate, hearthPlaybackSource: source)],
            externalSubtitles: [MobileExternalSubtitle(id: "ext-en", language: "en", detail: "OpenSubtitles")],
            hearthPlayback: controller
        )
        let backend = DirectNativeMobileBackend()
        let session = MobileNativePlayerSession(
            plan: plan, item: title, episode: nil, startAt: 0,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: .init(),
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistFinalReceipt: { _ in false }, persistProgressReceipt: { _ in false }
        )
        defer { session.stopWithoutSaving() }

        let deadline = ContinuousClock.now + .seconds(3)
        while session.audioTracks.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.audioTracks.map(\.label) == ["English 5.1"])
        #expect(session.subtitleTracks.map(\.label) == ["English"])
        #expect(session.externalSubtitles.map(\.id) == ["ext-en"])
    }

    @Test("403 open refusal renews link once and preserves Continue Watching startAt")
    func openRefusalRenewsOnceAndPreservesStartAt() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let source = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tmdb:movie:550", sourceOptionID: "opt-direct"
        ))
        let http = DirectNativeMobileHTTP(initialURL: "https://cdn.example/expired.mkv",
                                          renewedURL: "https://cdn.example/fresh.mkv")
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleMobile, interfaceLocale: "en-US", delivery: .lan
        )
        let title = MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Direct Native", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let choice = MobilePlaybackSource(id: "hearth-direct", label: "Direct Source", usesSourcePresentation: true)
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: try #require(URL(string: "https://media.test/id.mkv")),
            title: choice.label, container: .mkv
        )
        let plan = MobilePlaybackPlan(
            choice: choice,
            candidates: [MobilePlaybackPlan.Candidate(stream: candidate, hearthPlaybackSource: source)],
            hearthPlayback: controller
        )
        let backend = DirectNativeMobileBackend(refuseURL: "https://cdn.example/expired.mkv")
        let session = MobileNativePlayerSession(
            plan: plan, item: title, episode: nil, startAt: 1200,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: .init(),
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistFinalReceipt: { _ in false }, persistProgressReceipt: { _ in false }
        )
        defer { session.stopWithoutSaving() }

        let deadline = ContinuousClock.now + .seconds(3)
        while backend.loads.count < 2 || session.phase != .playing, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(backend.loads.map(\.url) == ["https://cdn.example/expired.mkv", "https://cdn.example/fresh.mkv"])
        #expect(backend.loads.map(\.startAt) == [1200, 1200])
        #expect(http.renewCount == 1)
        #expect(session.phase == .playing)
    }
}

private final class DirectNativeMobileHTTP: HTTPClient, @unchecked Sendable {
    let initialURL: String
    let renewedURL: String
    private let state = Mutex<Int>(0)

    init(initialURL: String = "https://cdn.example/direct.mkv",
         renewedURL: String = "https://cdn.example/fresh.mkv") {
        self.initialURL = initialURL
        self.renewedURL = renewedURL
    }

    var renewCount: Int { state.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let body: String
        switch url.path {
        case "/playback/capabilities":
            body = #"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#
        case "/playback/sessions":
            body = #"""
            {"allowedActions":["close","renew","replace"],"availability":"ready",
            "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"\#(initialURL)"},
            "sessionId":"session-ios-direct",
            "tracks":{"audio":[],"selection":{"audio":{"active":null,"fallback":false,"requested":"automatic"},
            "subtitle":{"active":null,"fallback":false,"requested":"off"}},"subtitles":[]},"v":1}
            """#
        case "/playback/sessions/session-ios-direct/renew":
            state.withLock { $0 += 1 }
            body = #"""
            {"allowedActions":["close","renew","replace"],"availability":"ready",
            "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"\#(renewedURL)"},
            "sessionId":"session-ios-direct",
            "tracks":{"audio":[],"selection":{"audio":{"active":null,"fallback":false,"requested":"automatic"},
            "subtitle":{"active":null,"fallback":false,"requested":"off"}},"subtitles":[]},"v":1}
            """#
        default:
            body = #"{"closed":true,"sessionId":"session-ios-direct","v":1}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (Data(body.utf8), response)
    }
}

@MainActor
private final class DirectNativeMobileBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    let refuseURL: String?
    private(set) var state = MobilePlaybackState.idle
    private(set) var failure: PlaybackFailure?
    private(set) var loads: [(url: String, startAt: TimeInterval)] = []
    private var continuation: AsyncStream<MobilePlaybackProgress>.Continuation?
    let audioTracks = [MediaTrack(id: 0, kind: .audio, label: "English 5.1", languageCode: "en")]
    let subtitleTracks = [MediaTrack(id: 1, kind: .subtitle, label: "English", languageCode: "en")]

    init(refuseURL: String? = nil) { self.refuseURL = refuseURL }

    func progress() -> AsyncStream<MobilePlaybackProgress> {
        AsyncStream { continuation in
            self.continuation = continuation
            continuation.yield(.init(time: 10, duration: 100))
        }
    }

    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        loads.append((url.absoluteString, startAt))
        if url.absoluteString == refuseURL {
            failure = PlaybackFailure(kind: "sourceRefused", code: 403)
            state = .failed("HTTP 403")
            return false
        }
        failure = nil
        state = .loading
        return true
    }

    func play() { state = .playing }
    func pause() { if state != .idle { state = .paused } }
    func stop() {
        state = .idle
        continuation?.finish()
    }
    func seek(to time: TimeInterval) async {}
    func selectTrack(_ track: MediaTrack) {}
    func clearSubtitle() {}
}
