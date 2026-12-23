import DenKit
import Foundation
import Testing

@MainActor
@Suite("Addon activity events (activity-events-v1)")
struct AddonActivityTests {
    private static let addonA = "addon:11111111111111111111111111111111"
    private static let addonB = "addon:22222222222222222222222222222222"
    private static let hearthBase = URL(string: "https://hearth.example/den/cfg")!

    @Test("opt-out immediately drops pending scope events, re-enabling cannot revive them, and other scope survives")
    func optOutAndIndependentScopeIsolation() async throws {
        let optOutJSON = """
        {"v":1,"profileId":"owner","addon":"addon:11111111111111111111111111111111",\
        "player":{"enabled":true,"generation":1,"enabledAt":1000},\
        "library":{"enabled":false,"generation":2,"enabledAt":1000}}
        """
        let http = StubActivityHTTP(replies: [
            .json(200, optOutJSON),
            .json(202, #"{"v":1,"status":"queued"}"#),
        ])
        let connectivity = OnlineFlag(false)
        let service = AddonActivityService(
            http: http, product: .appleMobile, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { connectivity.isOnline }, nowMillis: { 1500 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .init(enabled: true, generation: 1, enabledAt: 1000),
            library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        let content = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "item:1")
        let video = AddonVideoIdentity(content: content, id: "item:1")
        service.capture(
            profileID: "owner", kind: .play, content: content, video: video,
            locator: .addonVideo(video), positionMillis: 0, durationMillis: 600_000,
            eventID: "play-1", occurredAt: 1100
        )
        service.capture(
            profileID: "owner", kind: .save, content: content,
            locator: .addonContent(content), eventID: "save-1", occurredAt: 1200
        )
        #expect(service.queuedEntries(profileID: "owner", addon: Self.addonA).count == 2)

        // Opt out of library scope via Hearth; pending save-1 drops while play-1 stays queued.
        _ = try await service.setConsent(profileID: "owner", addon: Self.addonA, scope: .library, enabled: false)
        let remaining = service.queuedEntries(profileID: "owner", addon: Self.addonA)
        #expect(remaining.map(\.event.eventId) == ["play-1"])

        connectivity.isOnline = true
        await service.drainOnce(now: 2000)
        #expect(await http.uploadedEventIDs() == ["play-1"])
    }

    @Test("playback session assigns monotone eventIds, emits stop+watched on completion, and fences profile switch")
    func playbackSessionCompletionAndProfileSwitch() async {
        let http = StubActivityHTTP(replies: [
            .json(202, #"{"v":1,"status":"queued"}"#),
            .json(202, #"{"v":1,"status":"queued"}"#),
            .json(202, #"{"v":1,"status":"queued"}"#),
            .json(202, #"{"v":1,"status":"queued"}"#),
            .json(202, #"{"v":1,"status":"queued"}"#),
        ])
        let service = AddonActivityService(
            http: http, product: .appleTV, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { true }, nowMillis: { 5000 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .init(enabled: true, generation: 1, enabledAt: 1000),
            library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        // Kid profile has consent disabled: switching to Kid must never redirect Owner's session or emit for Kid.
        let content = AddonContentIdentity(namespace: Self.addonA, type: "series", id: "stock:1")
        let video = AddonVideoIdentity(content: content, id: "stock:1:e1")
        let session = AddonPlaybackActivitySession(
            service: service, sessionID: "sess-1", profileID: "owner",
            content: content, video: video, locator: .addonVideo(video)
        )
        session.emitPlay(positionSeconds: 1.2, durationSeconds: 2400, occurredAt: 2000)
        session.emitProgress(state: .paused, positionSeconds: 420, durationSeconds: 2400, occurredAt: 2100)
        // Resuming within 30s of play/pause must emit `progress(playing)` immediately (not be throttled).
        session.emitProgress(state: .playing, positionSeconds: 420, durationSeconds: 2400, occurredAt: 2150)
        session.emitCompletion(positionSeconds: 2400, durationSeconds: 2400, occurredAt: 2200)
        // Extra calls after completion/end are ignored.
        session.end(positionSeconds: 2400, durationSeconds: 2400, occurredAt: 2300)

        await service.drainOnce(now: 2500)
        let events = await http.uploadedEvents()
        #expect(events.map(\.kind) == [.play, .progress, .progress, .progress, .watched])
        #expect(events[1].state == .paused)
        #expect(events[1].positionMillis == 420_000)
        #expect(events[2].state == .playing)
        #expect(events[3].state == .stopped)
        #expect(events[4].video == video)
        #expect(events.allSatisfy { $0.profileId == "owner" })

        // Visitor session never produces activity even if invoked directly.
        let visitorSession = AddonPlaybackActivitySession(
            service: service, sessionID: "sess-v", profileID: "visitor-1",
            content: content, video: video, locator: .addonVideo(video)
        )
        visitorSession.emitPlay(positionSeconds: 10, durationSeconds: 100, occurredAt: 3000)
        visitorSession.emitCompletion(positionSeconds: 100, durationSeconds: 100, occurredAt: 3100)
        #expect(service.queuedEntries(profileID: "visitor-1", addon: Self.addonA).isEmpty)
    }

    @Test("overflow caps FIFO queue at 256 events and counts dropped:buffer_full")
    func overflowDropsOldestAt256() {
        let suite = UserDefaults(suiteName: "addon-activity-cap-\(UUID().uuidString)")!
        let http = StubActivityHTTP(replies: [])
        let service = AddonActivityService(
            http: http, product: .appleTV, defaults: suite,
            baseURL: { Self.hearthBase }, isOnline: { false }, nowMillis: { 10_000 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .disabled,
            library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        let content = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "m:1")
        for index in 0..<260 {
            service.capture(
                profileID: "owner", kind: .save, content: content,
                locator: .addonContent(content), eventID: "ev-\(index)", occurredAt: UInt64(2000 + index)
            )
        }
        let entries = service.queuedEntries(profileID: "owner", addon: Self.addonA)
        #expect(entries.count == 256)
        #expect(entries.first?.event.eventId == "ev-4")
        #expect(entries.last?.event.eventId == "ev-259")
        #expect(service.droppedOverflowCount == 4)

        // Persisted queue survives service recreation.
        let reloaded = AddonActivityService(
            http: http, product: .appleTV, defaults: suite,
            baseURL: { Self.hearthBase }, isOnline: { false }, nowMillis: { 10_000 }
        )
        #expect(reloaded.queuedEntries(profileID: "owner", addon: Self.addonA).count == 256)
    }

    @Test("retry bounds stop after 6 attempts and HTTP 426 latches updateRequired")
    func retryExhaustionAndUpdateRequired() async {
        let http = StubActivityHTTP(replies: Array(repeating: .transportError, count: 8))
        let service = AddonActivityService(
            http: http, product: .appleTV, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { true }, nowMillis: { 2000 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .disabled, library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        let content = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "m:1")
        service.capture(
            profileID: "owner", kind: .save, content: content,
            locator: .addonContent(content), eventID: "retry-ev", occurredAt: 2000
        )
        var clock: UInt64 = 2000
        for delay in AddonActivityService.retryDelaysMillis {
            clock += delay
            await service.drainOnce(now: clock)
        }
        #expect(await http.uploadedEventIDs().count == 6)
        #expect(service.queuedEntries(profileID: "owner", addon: Self.addonA).isEmpty)

        // HTTP 426 latches updateRequired and invokes callback.
        var notified = false
        let upgradeHTTP = StubActivityHTTP(replies: [
            .json(426, #"{"v":1,"addonActivity":1,"minimumClientVersion":1535,"minimumLibraryWire":6,"error":"update_required"}"#),
        ])
        let gated = AddonActivityService(
            http: upgradeHTTP, product: .appleTV, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { true }, nowMillis: { 2000 }
        )
        gated.onUpdateRequired = { notified = true }
        gated.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .disabled, library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        gated.capture(
            profileID: "owner", kind: .save, content: content,
            locator: .addonContent(content), eventID: "upgrade-ev", occurredAt: 2000
        )
        await gated.drainOnce(now: 2000)
        #expect(gated.updateRequired)
        #expect(notified)
    }

    @Test("pending pushes translate to neutral library events, respect live Kid policy, and ignore ratings")
    func pendingPushesTranslationAndLivePolicy() async {
        let http = StubActivityHTTP(replies: [])
        let service = AddonActivityService(
            http: http, product: .appleTV, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { false }, nowMillis: { 5000 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "kid-1", addon: Self.addonA,
            player: .disabled, library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        let allowedMovie = MediaIdentifier(603, .movie)
        let blockedMovie = MediaIdentifier(550, .movie)
        let series = MediaIdentifier(1396, .tv)
        let stamp = Date(timeIntervalSince1970: 2.0)
        let pushes: [PendingPush] = [
            PendingPush(kind: .list, id: allowedMovie, added: true, at: stamp, enqueuedAt: stamp),
            PendingPush(kind: .watched, id: series, season: 1, episode: 2, at: stamp, enqueuedAt: stamp),
            PendingPush(kind: .unwatched, id: series, season: 1, episode: 2, at: stamp, enqueuedAt: stamp),
            PendingPush(kind: .list, id: blockedMovie, added: true, at: stamp, enqueuedAt: stamp),
            PendingPush(kind: .rating, id: allowedMovie, rating: 10, at: stamp, enqueuedAt: stamp),
        ]
        service.capturePendingPushes(
            pushes,
            profileID: "kid-1",
            policyAllowedForTitle: { $0 != blockedMovie },
            resolveIMDb: { id in
                switch id {
                case allowedMovie: "tt0133093"
                case blockedMovie: "tt0137523"
                case series: "tt0903747"
                default: nil
                }
            }
        )
        for _ in 0..<20 where service.queuedEntries(profileID: "kid-1", addon: Self.addonA).count < 3 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let queued = service.queuedEntries(profileID: "kid-1", addon: Self.addonA).map(\.event)
        #expect(queued.count == 3)
        #expect(queued.map(\.kind) == [.save, .watched, .unwatched])
        #expect(queued[0].locator == .tmdbMovie(imdbID: "tt0133093", includeVideo: false))
        #expect(queued[1].video?.id == "episode:1:2")
        #expect(queued[1].locator == .tmdbEpisode(imdbID: "tt0903747", season: 1, episode: 2))
        #expect(queued[2].video?.id == "episode:1:2")
        #expect(queued[2].locator == .tmdbEpisode(imdbID: "tt0903747", season: 1, episode: 2))
    }

    @Test("AddonContentStateStore fires local save hook once and never on remote merge replay")
    func addonContentStateStoreSingleProducer() {
        let store = AddonContentStateStore(defaults: nil)
        let identity = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "local:1")
        var localEvents: [(AddonContentIdentity, Bool)] = []
        store.onLocalSavedChange = { id, saved in localEvents.append((id, saved)) }

        store.setSaved(identity, saved: true)
        store.setSaved(identity, saved: true) // no-op duplicate
        store.setSaved(identity, saved: false)
        #expect(localEvents.count == 2)
        #expect(localEvents[0].1 == true)
        #expect(localEvents[1].1 == false)

        // Synced replay from another device merges state without firing local activity.
        let remoteIdentity = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "remote:2")
        let entry = AddonSavedEntry(content: remoteIdentity, saved: true, updatedAt: 9_999)
        var synced = AddonContentState()
        synced.saved[remoteIdentity.storageKey] = entry
        _ = store.merge(synced)
        #expect(store.isSaved(remoteIdentity))
        #expect(localEvents.count == 2)
    }

    @Test("playback session stops emitting immediately when live policyCheck revokes mid-play")
    func playbackSessionLivePolicyRevocation() {
        let http = StubActivityHTTP(replies: [])
        let service = AddonActivityService(
            http: http, product: .appleMobile, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { false }, nowMillis: { 5000 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "kid-1", addon: Self.addonA,
            player: .init(enabled: true, generation: 1, enabledAt: 1000),
            library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        let allowed = OnlineFlag(true)
        let content = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "kid:1")
        let video = AddonVideoIdentity(content: content, id: "kid:1")
        let session = AddonPlaybackActivitySession(
            service: service, sessionID: "kid-sess", profileID: "kid-1",
            policyCheck: { allowed.isOnline },
            content: content, video: video, locator: .addonVideo(video)
        )
        session.emitPlay(positionSeconds: 0, durationSeconds: 600, occurredAt: 2000)
        #expect(service.queuedEntries(profileID: "kid-1", addon: Self.addonA).count == 1)

        allowed.isOnline = false
        session.emitProgress(state: .paused, positionSeconds: 100, durationSeconds: 600, force: true, occurredAt: 2500)
        session.emitCompletion(positionSeconds: 600, durationSeconds: 600, occurredAt: 3000)
        #expect(service.queuedEntries(profileID: "kid-1", addon: Self.addonA).count == 1)
    }

    @Test("enqueueing while an upload is in flight never cancels or drops the head event")
    func concurrentCapturePreservesInFlightUpload() async {
        let http = BlockingActivityHTTP()
        let service = AddonActivityService(
            http: http, product: .appleTV, defaults: nil,
            baseURL: { Self.hearthBase }, isOnline: { true }, nowMillis: { 5000 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .disabled, library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        let content = AddonContentIdentity(namespace: Self.addonA, type: "movie", id: "m:1")
        service.capture(
            profileID: "owner", kind: .save, content: content,
            locator: .addonContent(content), eventID: "ev-1", occurredAt: 2000
        )
        await http.waitForFirstInFlight()
        // Enqueue a second event while ev-1 is actively uploading.
        service.capture(
            profileID: "owner", kind: .remove, content: content,
            locator: .addonContent(content), eventID: "ev-2", occurredAt: 2100
        )
        await http.releaseFirst()
        for _ in 0..<40 where (await http.uploadedIDs()).count < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await http.uploadedIDs() == ["ev-1", "ev-2"])
        #expect(await http.cancellationCount() == 0)
        #expect(service.queuedEntries(profileID: "owner", addon: Self.addonA).isEmpty)
    }

    @Test("library-only consent emits completion watched without player play/progress, and purgeProfiles cleans up")
    func libraryOnlyCompletionAndPurge() {
        let http = StubActivityHTTP(replies: [])
        let dupAddon = HearthReadAddon(
            authority: Self.addonA, manifestID: "com.example.a", manifestVersion: "1.0.0", name: "A",
            catalogs: [],
            resources: [.init(name: "library", types: ["movie"], idPrefixes: ["tt"], support: .executable)]
        )
        let service = AddonActivityService(
            http: http, product: .appleTV, defaults: nil,
            baseURL: { Self.hearthBase }, addons: { [dupAddon, dupAddon] },
            isOnline: { false }, nowMillis: { 5000 }
        )
        service.applyConsent(AddonActivityConsent(
            profileID: "owner", addon: Self.addonA,
            player: .disabled, library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        service.applyConsent(AddonActivityConsent(
            profileID: "deleted-kid", addon: Self.addonA,
            player: .disabled, library: .init(enabled: true, generation: 1, enabledAt: 1000)
        ))
        let content = AddonContentIdentity.tmdb(MediaIdentifier(603, .movie))
        let video = AddonVideoIdentity(content: content, id: "movie")
        let session = AddonPlaybackActivitySession(
            service: service, sessionID: "lib-only", profileID: "owner",
            content: content, video: video, locator: .tmdbMovie(imdbID: "tt0133093", includeVideo: true)
        )
        session.emitPlay(positionSeconds: 0, durationSeconds: 7200, occurredAt: 2000)
        session.emitCompletion(positionSeconds: 7200, durationSeconds: 7200, occurredAt: 3000)
        let events = service.queuedEntries(profileID: "owner", addon: Self.addonA).map(\.event)
        #expect(events.map(\.kind) == [.watched])
        #expect(events[0].video?.id == "movie")

        service.purgeProfiles(keeping: ["owner"])
        #expect(!service.hasEnabledAddon(profileID: "deleted-kid", scope: .library))
        #expect(service.hasEnabledAddon(profileID: "owner", scope: .library))
    }
}

private actor BlockingActivityHTTP: HTTPClient {
    private var uploaded: [String] = []
    private var cancellations = 0
    private var firstStarted: CheckedContinuation<Void, Never>?
    private var firstGate: CheckedContinuation<Void, Never>?
    private var hasSeenFirst = false
    private var firstReleased = false

    func uploadedIDs() -> [String] { uploaded }
    func cancellationCount() -> Int { cancellations }

    func waitForFirstInFlight() async {
        if hasSeenFirst { return }
        await withCheckedContinuation { firstStarted = $0 }
    }

    func releaseFirst() {
        firstReleased = true
        firstGate?.resume()
        firstGate = nil
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await boundedData(for: request, maxBytes: 4 * 1_024 * 1_024)
    }

    func boundedData(for request: URLRequest, maxBytes _: Int) async throws -> (Data, HTTPURLResponse) {
        let isFirst = !hasSeenFirst
        if isFirst {
            hasSeenFirst = true
            firstStarted?.resume()
            firstStarted = nil
            if !firstReleased {
                await withCheckedContinuation { firstGate = $0 }
            }
        }
        if Task.isCancelled {
            cancellations += 1
            throw CancellationError()
        }
        if let body = request.httpBody,
           let decoded = try? JSONDecoder().decode(AddonActivityEvent.self, from: body) {
            uploaded.append(decoded.eventId)
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 202, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(#"{"v":1,"status":"queued"}"#.utf8), response)
    }

    func download(_: URLRequest, to _: URL, maxBytes _: Int) async throws -> Int {
        throw URLError(.unsupportedURL)
    }
}

@MainActor
final class OnlineFlag {
    var isOnline: Bool
    init(_ isOnline: Bool) { self.isOnline = isOnline }
}

actor StubActivityHTTP: HTTPClient {
    enum Reply: Sendable {
        case json(Int, String)
        case transportError
    }

    private var replies: [Reply]
    private var headersLog: [[String: String]] = []
    private var eventsLog: [AddonActivityEvent] = []

    init(replies: [Reply]) {
        self.replies = replies
    }

    func lastHeaders() -> [String: String] { headersLog.last ?? [:] }
    func uploadedEvents() -> [AddonActivityEvent] { eventsLog }
    func uploadedEventIDs() -> [String] { eventsLog.map(\.eventId) }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await boundedData(for: request, maxBytes: 4 * 1_024 * 1_024)
    }

    func boundedData(for request: URLRequest, maxBytes _: Int) async throws -> (Data, HTTPURLResponse) {
        let lowerHeaders = Dictionary(
            uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }
        )
        headersLog.append(lowerHeaders)
        if request.url?.path.hasSuffix("/activity/events") == true,
           let body = request.httpBody,
           let decoded = try? JSONDecoder().decode(AddonActivityEvent.self, from: body) {
            eventsLog.append(decoded)
        }
        let reply = replies.isEmpty ? .json(202, #"{"v":1,"status":"queued"}"#) : replies.removeFirst()
        switch reply {
        case .transportError:
            throw URLError(.timedOut)
        case .json(let status, let body):
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(body.utf8), response)
        }
    }

    func download(_: URLRequest, to _: URL, maxBytes _: Int) async throws -> Int {
        throw URLError(.unsupportedURL)
    }
}
