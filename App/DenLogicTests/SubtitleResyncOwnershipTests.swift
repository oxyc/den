import AetherEngine
import Foundation
import Testing
@testable import Den

/// The HTTP boundary deliberately ignores cancellation: these regressions prove the production controller's
/// ownership check, not a cooperative fake. Every wait is continuation-driven, so no timer or poll decides when
/// a response may arrive.
@MainActor
@Suite("Subtitle resync request ownership", .serialized)
struct SubtitleResyncOwnershipTests {
    private let contentKey = "tv-503-s1e1"

    @Test("same subtitle ID on another release publishes only the new release, even in reverse order",
          .timeLimit(.minutes(1)))
    func releaseABAIsFenced() async throws {
        let fixture = try Fixture(contentKey: contentKey)
        defer { fixture.cleanup() }
        let subtitle = sub("same")
        fixture.select(subtitle)
        fixture.source(stream: 0, release: "release-a")
        fixture.host.startSubtitleResync(for: subtitle)
        let old = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(old)

        fixture.source(stream: 1, release: "release-b")
        fixture.host.startSubtitleResync(for: subtitle)
        let current = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(current)
        #expect(old.sessionID == current.sessionID)
        #expect(old.sourceGeneration < current.sourceGeneration)

        await fixture.held.release(current, .synced(url: aligned("release-b"), viaSparse: false, offset: 2))
        await fixture.published.waitForCount(1)
        fixture.host.adjustSubtitleDelay(by: 0.5)
        let currentURL = fixture.host.currentSidecarURL
        #expect(fixture.host.subtitleTimingOffset == 2.5)

        await fixture.held.release(old, .synced(url: aligned("release-a"), viaSparse: true, offset: -8))
        await fixture.held.waitUntilReturned(old)
        await Task.yield()

        #expect(fixture.published.values.map(\.request) == [current])
        #expect(fixture.host.currentSidecarURL == currentURL)
        #expect(fixture.host.subtitleTimingOffset == 2.5, "the old release must not reset current manual tuning")
        #expect(fixture.model.toastMessage == "Subtitles re-synced · +2.0s")
        #expect(fixture.receipt(release: "release-a", subtitle: subtitle) == nil)
        #expect(fixture.receipt(release: "release-b", subtitle: subtitle)?.offset == 2)
        #expect(fixture.host.subtitleChoice == .external(subtitle.id))
    }

    @Test("an old audible-track result cannot overwrite the newer track's URL, notice, or receipt",
          .timeLimit(.minutes(1)))
    func audioTrackChangeIsFenced() async throws {
        let fixture = try Fixture(contentKey: contentKey)
        defer { fixture.cleanup() }
        let subtitle = sub("audio")
        fixture.select(subtitle)
        fixture.source(stream: 0, release: "release-audio")
        fixture.host.selectedAudioID = 3
        fixture.host.startSubtitleResync(for: subtitle)
        let old = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(old)

        fixture.host.pickAudioTrack(track(7))
        fixture.host.startSubtitleResync(for: subtitle)
        let current = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(current)
        #expect((old.audioStreamIndex, current.audioStreamIndex) == (3, 7))

        await fixture.held.release(current, .synced(url: aligned("audio-7"), viaSparse: false, offset: 0.7))
        await fixture.published.waitForCount(1)
        await fixture.held.release(old, .failed(.service))
        await fixture.held.waitUntilReturned(old)
        await Task.yield()

        #expect(fixture.published.values.map(\.request) == [current])
        #expect(fixture.host.currentSidecarURL == aligned("audio-7"))
        #expect(fixture.model.toastMessage == "Subtitles re-synced · +0.7s")
        #expect(fixture.receipt(release: "release-audio", subtitle: subtitle)?.audioStreamIndex == 7)
    }

    @Test("a changed subtitle and a repeated request both reject reverse-order completions",
          .timeLimit(.minutes(1)))
    func subtitleAndNewestRequestAreFenced() async throws {
        let fixture = try Fixture(contentKey: contentKey)
        defer { fixture.cleanup() }
        let first = sub("first")
        let second = sub("second")
        fixture.options([first, second])
        fixture.select(first)
        fixture.source(stream: 0, release: "release-selection")
        fixture.host.startSubtitleResync(for: first)
        let oldSelection = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(oldSelection)

        fixture.select(second)
        fixture.host.startSubtitleResync(for: second)
        let repeatedOld = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(repeatedOld)
        fixture.host.startSubtitleResync(for: second)
        let newest = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(newest)
        #expect(repeatedOld.sequence < newest.sequence)

        await fixture.held.release(newest, .synced(url: aligned("newest"), viaSparse: false, offset: 1.5))
        await fixture.published.waitForCount(1)
        await fixture.held.release(repeatedOld, .failed(.service))
        await fixture.held.release(oldSelection,
                                   .synced(url: aligned("wrong-subtitle"), viaSparse: false, offset: -4))
        await fixture.held.waitUntilReturned(repeatedOld)
        await fixture.held.waitUntilReturned(oldSelection)
        await Task.yield()

        #expect(fixture.published.values.map(\.request) == [newest])
        #expect(fixture.host.subtitleChoice == .external(second.id))
        #expect(fixture.host.currentSidecarURL == aligned("newest"))
        #expect(fixture.model.toastMessage == "Subtitles re-synced · +1.5s")
        #expect(fixture.receipt(release: "release-selection", subtitle: first) == nil)
        #expect(fixture.receipt(release: "release-selection", subtitle: second)?.offset == 1.5)
    }

    @Test("disposal retires the session and retains no request that can publish later",
          .timeLimit(.minutes(1)))
    func disposalIsFenced() async throws {
        let fixture = try Fixture(contentKey: contentKey)
        defer { fixture.cleanup() }
        let subtitle = sub("dispose")
        fixture.select(subtitle)
        fixture.source(stream: 0, release: "release-disposed")
        fixture.host.subtitleDelay = -3
        fixture.host.startSubtitleResync(for: subtitle)
        let request = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(request)

        fixture.host.invalidateSubtitleResyncSession()
        #expect(fixture.host.subtitleResyncRequest == nil, "the controller retains no retired media request")
        await fixture.held.release(request,
                                   .synced(url: aligned("disposed"), viaSparse: false, offset: -9))
        await fixture.held.waitUntilReturned(request)
        await Task.yield()

        #expect(fixture.published.values.isEmpty)
        #expect(fixture.host.currentSidecarURL == subtitle.url)
        #expect(fixture.host.subtitleDelay == -3)
        #expect(fixture.receipt(release: "release-disposed", subtitle: subtitle) == nil)
        #expect(fixture.model.toastMessage == "Re-syncing subtitles with audio…",
                "a retired completion must not invent a success/failure notice")
    }

    @Test("a current failure preserves timing and its retry may publish normally", .timeLimit(.minutes(1)))
    func currentFailureThenRetry() async throws {
        let fixture = try Fixture(contentKey: contentKey)
        defer { fixture.cleanup() }
        let subtitle = sub("retry")
        fixture.select(subtitle)
        fixture.source(stream: 0, release: "release-retry")
        fixture.host.subtitleDelay = -2.5
        fixture.host.startSubtitleResync(for: subtitle)
        let failure = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(failure)
        await fixture.held.release(failure, .failed(.network))
        await fixture.published.waitForCount(1)

        #expect(fixture.host.currentSidecarURL == subtitle.url)
        #expect(fixture.host.subtitleDelay == -2.5)
        #expect(fixture.model.toastMessage == "Re-sync failed: network error")
        #expect(fixture.receipt(release: "release-retry", subtitle: subtitle) == nil)

        fixture.host.startSubtitleResync(for: subtitle)
        let retry = try #require(fixture.host.subtitleResyncRequest)
        await fixture.held.waitUntilStarted(retry)
        await fixture.held.release(retry, .synced(url: aligned("retry"), viaSparse: true, offset: -1))
        await fixture.published.waitForCount(2)

        #expect(fixture.published.values.map(\.request) == [failure, retry])
        #expect(fixture.host.currentSidecarURL == aligned("retry"))
        #expect(fixture.host.subtitleDelay == 0)
        #expect(fixture.model.toastMessage == "Subtitles re-synced · -1.0s")
        #expect(fixture.receipt(release: "release-retry", subtitle: subtitle)
            == SubtitleResyncReceiptStore.Receipt(
                offset: -1, viaSparse: true, audioStreamIndex: retry.audioStreamIndex
            ))
    }

    private func sub(_ id: String) -> PlayerHost.ExternalSub {
        let url = subtitleFixture(id)
        return PlayerHost.ExternalSub(id: id, language: "en",
                                      url: url, release: "sub-\(id)")
    }

    private func aligned(_ id: String) -> URL {
        subtitleFixture("aligned-\(id)")
    }

    /// Use a real, local SRT so controller tests do not let DNS/decoder failure mutate selection while the
    /// deliberately held resync response is exercising request ownership.
    private func subtitleFixture(_ id: String) -> URL {
        let safeID = id.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-subtitle-resync-\(safeID).srt")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "1\n00:00:00,000 --> 00:00:01,000\nTest\n".write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    private func track(_ id: Int) -> TrackInfo {
        TrackInfo(id: id, name: "English", codec: "aac", language: "eng", channels: 2, bitrate: 192_000,
                  isDefault: false, isForced: false, isHearingImpaired: false, isCommentary: false)
    }

    @MainActor
    private final class Fixture {
        let host: PlayerHostController
        let model = PlayerModel(candidates: [])
        let held = HeldResponses()
        let published = Publications()
        let defaults: UserDefaults
        private let suite: String
        private let contentKey: String

        init(contentKey: String) throws {
            self.contentKey = contentKey
            suite = "SubtitleResyncOwnershipTests.\(UUID().uuidString)"
            defaults = try #require(UserDefaults(suiteName: suite))
            host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(contentKey: contentKey),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
            let operation = held
            let noticeModel = model
            let store = defaults
            let publications = published
            host.onResync = { request in await operation.response(for: request) }
            host.onResyncStarted = { _ in
                noticeModel.showResyncNotice(.subtitleProgress, locale: Locale(identifier: "en_US"))
            }
            host.onResyncPublished = { request, outcome in
                PlayerView.publishSubtitleResync(
                    outcome, request: request, model: noticeModel,
                    locale: Locale(identifier: "en_US"), defaults: store
                )
                publications.append(request, outcome)
            }
        }

        func cleanup() { defaults.removePersistentDomain(forName: suite) }

        func options(_ subtitles: [PlayerHost.ExternalSub]) {
            host.setSubtitleOptions(external: subtitles, allowedLanguages: [], maxPerLanguage: 3)
        }

        func select(_ subtitle: PlayerHost.ExternalSub) {
            options([subtitle])
            // Keep the ownership tests deterministic and transport-free. `setSubtitleOptions` is the production
            // inventory-change path and cancels a request for a subtitle that disappeared; direct selection state
            // then lets `finishSubtitleResync` exercise its exact authority checks without starting Aether I/O.
            host.subtitleChoice = .external(subtitle.id)
            host.currentSidecarURL = subtitle.url
            host.subtitleResyncOffset = 0
            host.subtitleDelay = 0
        }

        func source(stream: Int, release: String) {
            host.setSubtitleResyncSource(.init(
                streamID: stream,
                streamURL: URL(string: "https://stream.example/\(release)")!,
                releaseIdentity: release
            ))
        }

        func receipt(release: String, subtitle: PlayerHost.ExternalSub) -> SubtitleResyncReceiptStore.Receipt? {
            SubtitleResyncReceiptStore.receipt(contentKey: contentKey, releaseIdentity: release,
                                                subtitleURL: subtitle.url, defaults: defaults)
        }
    }

    private actor HeldResponses {
        typealias Outcome = PlayerHost.SubtitleResyncOutcome
        private var continuations: [String: CheckedContinuation<Outcome, Never>] = [:]
        private var started: Set<String> = []
        private var startWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
        private var returned: Set<String> = []
        private var returnWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

        func response(for request: PlayerHost.SubtitleResyncRequest) async -> Outcome {
            let key = Self.key(request)
            started.insert(key)
            startWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
            let value = await withCheckedContinuation { continuations[key] = $0 }
            returned.insert(key)
            returnWaiters.removeValue(forKey: key)?.forEach { $0.resume() }
            return value
        }

        func waitUntilStarted(_ request: PlayerHost.SubtitleResyncRequest) async {
            let key = Self.key(request)
            guard !started.contains(key) else { return }
            await withCheckedContinuation { startWaiters[key, default: []].append($0) }
        }

        func waitUntilReturned(_ request: PlayerHost.SubtitleResyncRequest) async {
            let key = Self.key(request)
            guard !returned.contains(key) else { return }
            await withCheckedContinuation { returnWaiters[key, default: []].append($0) }
        }

        func release(_ request: PlayerHost.SubtitleResyncRequest, _ outcome: Outcome) {
            continuations.removeValue(forKey: Self.key(request))?.resume(returning: outcome)
        }

        private static func key(_ request: PlayerHost.SubtitleResyncRequest) -> String {
            "\(request.sessionID.uuidString):\(request.sequence)"
        }
    }

    @MainActor
    private final class Publications {
        struct Value {
            let request: PlayerHost.SubtitleResyncRequest
            let outcome: PlayerHost.SubtitleResyncOutcome
        }

        private(set) var values: [Value] = []
        private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

        func append(_ request: PlayerHost.SubtitleResyncRequest, _ outcome: PlayerHost.SubtitleResyncOutcome) {
            values.append(.init(request: request, outcome: outcome))
            let ready = waiters.filter { values.count >= $0.count }
            waiters.removeAll { values.count >= $0.count }
            ready.forEach { $0.continuation.resume() }
        }

        func waitForCount(_ count: Int) async {
            guard values.count < count else { return }
            await withCheckedContinuation { waiters.append((count, $0)) }
        }
    }
}
