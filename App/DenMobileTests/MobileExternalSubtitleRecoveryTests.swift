@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Testing

@Suite("Mobile external subtitle recovery", .serialized)
@MainActor
struct MobileExternalSubtitleRecoveryTests {
    @Test("a delayed manual failure preserves the old track and retry replaces it only after success")
    func manualFailureAndRetry() async throws {
        let http = ControlledSubtitleHTTP()
        let fixture = try await player(http: http, preferences: .init(subtitlePreference: .off))
        defer { fixture.session.stopWithoutSaving() }
        let embedded = try #require(fixture.backend.subtitleTracks.first)
        let external = try #require(fixture.session.externalSubtitles.first)
        fixture.session.select(embedded)

        fixture.session.selectExternalSubtitle(external)
        #expect(await http.waitForRequests(1))
        #expect(fixture.session.selectedSubtitleTrackID == embedded.id)
        #expect(fixture.backend.selectedSubtitleTrackID == embedded.id)
        await http.respond(to: 0, status: 500, body: Data())
        await waitUntil { fixture.session.failedExternalSubtitle == external }

        #expect(fixture.session.selectedSubtitleTrackID == embedded.id)
        #expect(fixture.backend.selectedSubtitleTrackID == embedded.id)
        #expect(fixture.session.failedExternalSubtitleName?.contains("English") == true)
        #expect(fixture.session.externalSubtitleRetryAvailable)

        fixture.session.retryExternalSubtitle()
        #expect(await http.waitForRequests(2))
        #expect(fixture.session.failedExternalSubtitle == external,
                "the player keeps the retry notice visible while the replacement is loading")
        #expect(fixture.session.selectedSubtitleTrackID == embedded.id,
                "retry keeps the working subtitle until its replacement has cues")
        await http.respond(to: 1, status: 200, body: Self.validSRT)
        await waitUntil { fixture.session.selectedExternalSubtitleID == external.id }

        #expect(fixture.session.selectedSubtitleTrackID == nil)
        #expect(fixture.backend.selectedSubtitleTrackID == nil)
        #expect(fixture.session.subtitleLoadError == nil)
        #expect(!fixture.session.externalSubtitleRetryAvailable)
    }

    @Test("automatic external failure remains visible without clearing the asset subtitle first")
    func automaticFailure() async throws {
        let http = ControlledSubtitleHTTP()
        let fixture = try await player(
            http: http, preferences: .init(subtitlePreference: .language("en")),
            includesEmbeddedSubtitle: false
        )
        defer { fixture.session.stopWithoutSaving() }

        #expect(await http.waitForRequests(1))
        #expect(fixture.backend.clearSubtitleCount == 0,
                "automatic replacement must leave the asset's current subtitle intact while loading")
        await http.respond(to: 0, status: 404, body: Data())
        await waitUntil { fixture.session.failedExternalSubtitle != nil }

        #expect(fixture.session.subtitleLoadError == "That subtitle couldn’t be loaded.")
        #expect(fixture.session.externalSubtitleRetryAvailable)
        #expect(fixture.backend.clearSubtitleCount == 0)
    }

    @Test("a replacement choice retires an older pending subtitle response")
    func replacementWhilePending() async throws {
        let http = ControlledSubtitleHTTP()
        let fixture = try await player(http: http, preferences: .init(subtitlePreference: .off))
        defer { fixture.session.stopWithoutSaving() }
        let embedded = try #require(fixture.backend.subtitleTracks.first)
        let external = try #require(fixture.session.externalSubtitles.first)

        fixture.session.selectExternalSubtitle(external)
        #expect(await http.waitForRequests(1))
        fixture.session.select(embedded)
        await http.respond(to: 0, status: 200, body: Self.validSRT)
        #expect(await http.waitForResponses(1))
        for _ in 0..<10 { await Task.yield() }

        #expect(fixture.session.selectedSubtitleTrackID == embedded.id)
        #expect(fixture.session.selectedExternalSubtitleID == nil)
        #expect(fixture.session.subtitleLoadError == nil)
        #expect(fixture.backend.selectedSubtitleTrackID == embedded.id)
    }

    @Test("profile retirement fences a pending failure and its retry")
    func profileRetirementWhilePending() async throws {
        let http = ControlledSubtitleHTTP()
        let fixture = try await player(http: http, preferences: .init(subtitlePreference: .off))
        let external = try #require(fixture.session.externalSubtitles.first)

        fixture.session.selectExternalSubtitle(external)
        #expect(await http.waitForRequests(1))
        fixture.state.showPairing()
        fixture.session.settleAuthorityLoss()
        await http.respond(to: 0, status: 500, body: Data())
        #expect(await http.waitForResponses(1))
        for _ in 0..<10 { await Task.yield() }

        #expect(fixture.session.phase == .authorityLost)
        #expect(fixture.session.subtitleLoadError == nil)
        #expect(!fixture.session.externalSubtitleRetryAvailable)
    }

    private struct Fixture {
        let state: MobileAppState
        let session: MobileNativePlayerSession
        let backend: SubtitlePlaybackBackend
    }

    private func player(
        http: ControlledSubtitleHTTP, preferences: PairedPlaybackPreferences,
        includesEmbeddedSubtitle: Bool = true
    ) async throws -> Fixture {
        let title = MediaItem(
            identifier: MediaIdentifier(516_001, .movie), title: "Subtitle recovery", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 8, releaseDate: nil
        )
        let state = MobileAppState(
            secure: InMemorySecureStore(),
            testingLibrarySeed: [LibraryRecord(
                id: title.identifier, status: .watchlist, addedAt: Date(), title: title.title, at: Date()
            )]
        )
        let library = try #require(state.library)
        let external = MobileExternalSubtitle(
            id: "external-subtitle-0", language: "en", detail: "Recovery track"
        )
        let subtitle = AddonSubtitle(
            id: "provider-track", url: URL(string: "https://subtitles.test/recovery.srt")!, language: "en"
        )
        let choice = MobilePlaybackSource(id: "subtitle-release", label: "Subtitle release")
        let candidate = StreamCandidate(
            id: choice.id, origin: .addon, url: URL(string: "https://media.test/title.mp4")!,
            title: choice.label, container: .mp4
        )
        let backend = SubtitlePlaybackBackend(includesEmbeddedSubtitle: includesEmbeddedSubtitle)
        let session = MobileNativePlayerSession(
            plan: MobilePlaybackPlan(
                choice: choice, candidate: candidate, externalSubtitles: [external],
                subtitleCapability: MobileSubtitleCapability(subtitles: [subtitle], http: http)
            ),
            item: title, episode: nil, startAt: 0,
            state: state, library: library, context: MobileContentContext(state: state, library: library),
            session: nil, metadataAuthorityRevision: nil, preferences: preferences,
            backend: MobilePlaybackBackend(implementation: backend, replacementFactory: { _ in backend }),
            persistFinalReceipt: { _ in false }, persistProgressReceipt: { _ in false }
        )
        #expect(await backend.waitUntilPlaying())
        return Fixture(state: state, session: session, backend: backend)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    private static let validSRT = Data("1\n00:00:01,000 --> 00:00:03,000\nRecovered".utf8)
}

private actor ControlledSubtitleHTTP: HTTPClient {
    private struct Reply: Sendable {
        let status: Int
        let body: Data
    }
    private var requestURLs: [URL] = []
    private var continuations: [Int: CheckedContinuation<Reply, Never>] = [:]
    private var earlyReplies: [Int: Reply] = [:]
    private var returnedResponses = 0

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let index = requestURLs.count
        requestURLs.append(url)
        let reply: Reply
        if let early = earlyReplies.removeValue(forKey: index) {
            reply = early
        } else {
            reply = await withCheckedContinuation { continuations[index] = $0 }
        }
        returnedResponses += 1
        guard let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: nil,
            headerFields: ["Content-Type": "application/x-subrip"]
        ) else { throw URLError(.badServerResponse) }
        return (reply.body, response)
    }

    func waitForRequests(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while requestURLs.count < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return requestURLs.count >= count
    }

    func waitForResponses(_ count: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while returnedResponses < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return returnedResponses >= count
    }

    func respond(to index: Int, status: Int, body: Data) {
        let reply = Reply(status: status, body: body)
        if let continuation = continuations.removeValue(forKey: index) {
            continuation.resume(returning: reply)
        } else {
            earlyReplies[index] = reply
        }
    }
}

@MainActor
private final class SubtitlePlaybackBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    private(set) var state = MobilePlaybackState.idle
    private var continuation: AsyncStream<MobilePlaybackProgress>.Continuation?
    let audioTracks: [MediaTrack] = []
    let subtitleTracks: [MediaTrack]
    private(set) var selectedSubtitleTrackID: Int?
    private(set) var clearSubtitleCount = 0

    init(includesEmbeddedSubtitle: Bool) {
        subtitleTracks = includesEmbeddedSubtitle
            ? [MediaTrack(id: 7, kind: .subtitle, label: "English embedded", languageCode: "en")]
            : []
    }

    func progress() -> AsyncStream<MobilePlaybackProgress> {
        AsyncStream { continuation in
            self.continuation = continuation
            continuation.yield(.init(time: 0, duration: 2_400))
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
    func selectTrack(_ track: MediaTrack) {
        if track.kind == .subtitle { selectedSubtitleTrackID = track.id }
    }
    func clearSubtitle() {
        clearSubtitleCount += 1
        selectedSubtitleTrackID = nil
    }

    func waitUntilPlaying() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while (state != .playing || continuation == nil), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return state == .playing && continuation != nil
    }
}
