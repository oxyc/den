@testable import Den
import DenKit
import Foundation
import Synchronization
import Testing

@Suite("Mobile neutral playback regressions")
@MainActor
struct MobileNeutralPlaybackRegressionTests {
    @Test("validSources keeps description-only Hearth source presentations")
    func descriptionOnlySourcePresentationSurvivesValidation() {
        let descriptionOnly = MobilePlaybackSource(
            id: "hearth-1",
            label: "",
            detail: "4K HDR · Ready",
            facts: .init(),
            primaryAction: .play,
            usesSourcePresentation: true
        )
        let emptyLegacy = MobilePlaybackSource(
            id: "legacy-empty",
            label: "   ",
            detail: "Ignored legacy detail",
            facts: .init(),
            usesSourcePresentation: false
        )
        let valid = MobileNativePlaybackCoordinator.validSources([descriptionOnly, emptyLegacy])
        #expect(valid.map(\.id) == ["hearth-1"])
    }

    @Test("Hearth playback clears legacy external subtitles and auto-dismisses failed track notices")
    func hearthSessionClearsExternalSubtitlesAndAutoDismissesTrackFailureNotice() async throws {
        let (state, session) = try makeHearthSessionFixture()
        _ = state
        session.hearthTransientNoticeDuration = .milliseconds(60)
        defer { session.stopWithoutSaving() }

        let started = await waitUntil { !session.subtitleTracks.isEmpty }
        #expect(started)
        #expect(session.externalSubtitles.isEmpty)
        #expect(session.selectedExternalSubtitleID == nil)
        #expect(session.hearthHealthNotice == "Slow upstream")

        let spanish = try #require(session.subtitleTracks.first)
        session.select(spanish)
        let showedFailure = await waitUntil { session.hearthHealthNotice == "Spanish subtitle unavailable" }
        #expect(showedFailure)

        let restoredHealth = await waitUntil { session.hearthHealthNotice == "Slow upstream" }
        #expect(restoredHealth)
    }

    @Test("a refused Hearth source is replaced by the next ready release, past one still preparing")
    func refusedHearthSourceMovesToTheNextReadyRelease() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let http = HearthReplacementHTTP()
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleMobile, interfaceLocale: "en-US", delivery: .lan
        )
        let title = MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Neutral Regression", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let choice = MobilePlaybackSource(id: "hearth-a", label: "Neutral Source", usesSourcePresentation: true)
        let candidates = try [("option-a", true), ("option-b", false), ("option-c", true)].map { option, ready in
            MobilePlaybackPlan.Candidate(
                stream: StreamCandidate(
                    id: option, origin: .addon, url: try #require(URL(string: "https://media.test/\(option).mkv")),
                    title: option, container: .mkv
                ),
                isReady: ready,
                hearthPlaybackSource: try #require(HearthPlaybackSource(
                    baseURL: baseURL, contentRef: "tmdb:movie:550", sourceOptionID: option
                ))
            )
        }
        let backend = HearthRegressionBackend()
        let session = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: candidates, externalSubtitles: [],
                                     hearthPlayback: controller),
            item: title, episode: nil, startAt: 0,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: .init(),
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistFinalReceipt: { _ in false }, persistProgressReceipt: { _ in false }
        )
        defer { session.stopWithoutSaving() }

        let replaced = await waitUntil { http.askedOptions.contains("option-c") }
        #expect(replaced)
        #expect(http.askedOptions == ["option-a", "option-c"])
    }

    @Test("not_found Hearth source skips retry, marks dead, and forwards startAt on start and replace")
    func notFoundHearthSourceSkipsRetryMarksDeadAndForwardsStartAt() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let http = HearthReplacementHTTP(includeRetryAction: true, failureCode: "not_found")
        let controller = HearthPlaybackSessionController(
            http: http, product: .appleMobile, interfaceLocale: "en-US", delivery: .lan
        )
        let uniqueID = Int.random(in: 700_000...999_999)
        let title = MediaItem(
            identifier: MediaIdentifier(uniqueID, .movie), title: "Fast Fallback", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let choice = MobilePlaybackSource(id: "hearth-a", label: "Neutral Source", usesSourcePresentation: true)
        let deadIdentity = "opt:option-a-\(uniqueID)"
        let candidates = try [("option-a", deadIdentity), ("option-c", "opt:option-c-\(uniqueID)")].map { option, id in
            MobilePlaybackPlan.Candidate(
                stream: StreamCandidate(
                    id: option, origin: .addon, url: try #require(URL(string: "https://media.test/\(option).mkv")),
                    title: option, container: .mkv
                ),
                isReady: true,
                hearthPlaybackSource: try #require(HearthPlaybackSource(
                    baseURL: baseURL, contentRef: "tmdb:movie:\(uniqueID)", sourceOptionID: option
                )),
                identity: id
            )
        }
        let backend = HearthRegressionBackend()
        let session = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(choice: choice, candidates: candidates, externalSubtitles: [],
                                     hearthPlayback: controller),
            item: title, episode: nil, startAt: 417,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: .init(),
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistFinalReceipt: { _ in false }, persistProgressReceipt: { _ in false }
        )
        defer { session.stopWithoutSaving() }

        let replaced = await waitUntil { http.askedOptions.contains("option-c") }
        #expect(replaced)
        #expect(http.askedOptions == ["option-a", "option-c"])
        #expect(http.retried == false)
        #expect(http.startAts == [417, 417])
        let contentKey = DeadStreamStore.contentKey(title.identifier, season: nil, episode: nil)
        #expect(DeadStreamStore.standard.liveIdentities().contains("\(contentKey)|\(deadIdentity)"))
    }

    private func makeHearthSessionFixture() throws -> (MobileAppState, MobileNativePlayerSession) {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080"))
        let source = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "tmdb:movie:550", sourceOptionID: "option-a"
        ))
        let controller = makeHearthController()
        let title = MediaItem(
            identifier: MediaIdentifier(550, .movie), title: "Neutral Regression", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let choice = MobilePlaybackSource(id: "hearth-1", label: "Neutral Source", usesSourcePresentation: true)
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: try #require(URL(string: "https://media.test/id.mkv")),
            title: choice.label, container: .mkv
        )
        let plan = MobilePlaybackPlan(
            choice: choice,
            candidates: [MobilePlaybackPlan.Candidate(stream: candidate, hearthPlaybackSource: source)],
            externalSubtitles: [MobileExternalSubtitle(id: "external-subtitle-0", language: "en", detail: "Legacy")],
            hearthPlayback: controller
        )
        let backend = HearthRegressionBackend()
        let session = MobileNativePlayerSession(
            plan: plan, item: title, episode: nil, startAt: 0,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: .init(),
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistFinalReceipt: { _ in false }, persistProgressReceipt: { _ in false }
        )
        return (state, session)
    }

    private func makeHearthController() -> HearthPlaybackSessionController {
        let ready = #"""
        {"allowedActions":["select_tracks","close"],"availability":"ready",
        "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/film.mkv"},
        "healthNotices":[{"displayText":"Slow upstream"}],
        "sessionId":"session-ios-1",
        "tracks":{"audio":[{"handle":"aud-en","label":"English","language":"en"}],
        "selection":{"audio":{"active":"aud-en","fallback":false,"requested":"aud-en"},
        "subtitle":{"active":null,"fallback":false,"requested":"off"}},
        "subtitles":[{"handle":"sub-es","label":"Spanish","language":"es"}]},
        "v":1}
        """#
        let trackFailed = #"""
        {"allowedActions":["select_tracks","close"],"availability":"unavailable",
        "failure":{"code":"track_unavailable","displayText":"Spanish subtitle unavailable","scope":"source"},
        "sessionId":"session-ios-1","v":1}
        """#
        let http = HearthRegressionHTTP(responses: [
            "/playback/capabilities": Data(#"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#.utf8),
            "/playback/sessions": Data(ready.utf8),
            "/playback/sessions/session-ios-1/tracks": Data(trackFailed.utf8),
            "/playback/sessions/session-ios-1/close": Data(#"{"closed":true,"sessionId":"session-ios-1","v":1}"#.utf8),
        ])
        return HearthPlaybackSessionController(
            http: http, product: .appleMobile, interfaceLocale: "en-US", delivery: .lan
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

private final class HearthRegressionHTTP: HTTPClient, @unchecked Sendable {
    let responses: [String: Data]
    init(responses: [String: Data]) { self.responses = responses }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let data = responses[url.path] ?? Data("{}".utf8)
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (data, response)
    }
}

/// Refuses `option-a` as a source that may be replaced, delivers any other, and records each option asked for.
private final class HearthReplacementHTTP: HTTPClient, @unchecked Sendable {
    private struct Recorded {
        var asked: [String] = []
        var retried = false
        var startAts: [Double] = []
    }
    let includeRetryAction: Bool
    let failureCode: String
    private let state = Mutex(Recorded())
    var askedOptions: [String] { state.withLock(\.asked) }
    var retried: Bool { state.withLock(\.retried) }
    var startAts: [Double] { state.withLock(\.startAts) }

    init(includeRetryAction: Bool = false, failureCode: String = "source_unavailable") {
        self.includeRetryAction = includeRetryAction
        self.failureCode = failureCode
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        let json = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let option = ["option-a", "option-b", "option-c"].first { body.contains("\"\($0)\"") }
        state.withLock {
            if let option { $0.asked.append(option) }
            if url.path.hasSuffix("/retry") { $0.retried = true }
            if let startAt = json?["startAt"] as? Double { $0.startAts.append(startAt) }
        }
        let actions = includeRetryAction ? #"["replace","retry","close"]"# : #"["replace","close"]"#
        let answer: String
        if url.path == "/playback/capabilities" {
            answer = #"{"minimumClientVersion":1533,"playbackSessions":1,"v":1}"#
        } else if option == "option-a" {
            answer = #"""
            {"allowedActions":\#(actions),"availability":"unavailable",
            "failure":{"code":"\#(failureCode)","displayText":"This release is gone","scope":"source"},
            "sessionId":"session-ios-1","v":1}
            """#
        } else if option != nil {
            answer = #"""
            {"allowedActions":["close"],"availability":"ready",
            "delivery":{"expiresAt":1893456000000,"kind":"lan","url":"/media/film.mkv"},
            "sessionId":"session-ios-1","v":1}
            """#
        } else {
            answer = #"{"closed":true,"sessionId":"session-ios-1","v":1}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (Data(answer.utf8), response)
    }
}

@MainActor
private final class HearthRegressionBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    private(set) var state = MobilePlaybackState.idle
    private var continuation: AsyncStream<MobilePlaybackProgress>.Continuation?
    let audioTracks: [MediaTrack] = []
    let subtitleTracks: [MediaTrack] = []

    func progress() -> AsyncStream<MobilePlaybackProgress> {
        AsyncStream { continuation in
            self.continuation = continuation
            continuation.yield(.init(time: 10, duration: 100))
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
