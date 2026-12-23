import AetherEngine
import AVFoundation
import DenKit
import Foundation
import Observation
import Testing
import UIKit
@testable import Den

private final class TrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
    private struct State {
        var registrations = 0
        var removals = 0
        var activeTokens: Set<ObjectIdentifier> = []
    }

    private let lock = NSLock()
    private var state = State()

    var registrations: Int { lock.withLock { state.registrations } }
    var removals: Int { lock.withLock { state.removals } }
    var activeRegistrations: Int { lock.withLock { state.activeTokens.count } }

    override func addObserver(forName name: NSNotification.Name?, object obj: Any?,
                              queue: OperationQueue?,
                              using block: @Sendable @escaping (Notification) -> Void) -> NSObjectProtocol {
        let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        lock.withLock {
            state.registrations += 1
            state.activeTokens.insert(ObjectIdentifier(token as AnyObject))
        }
        return token
    }

    override func removeObserver(_ observer: Any) {
        lock.withLock {
            if state.activeTokens.remove(ObjectIdentifier(observer as AnyObject)) != nil {
                state.removals += 1
            }
        }
        super.removeObserver(observer)
    }
}

/// The player's main-thread budget: the transport-bar menu is rebuilt only when what it shows changes, and
/// the stream list is a pure function of inputs that don't move with the playhead.
@MainActor
@Suite("Player main-thread work")
struct PlayerMainThreadTests {
    private func host(captionSettingsCenter: NotificationCenter = .default,
                      captionSettingsName: Notification.Name = CaptionAppearance.settingsChanged) throws
        -> PlayerHostController {
        PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                             onShowStreams: nil, onShowDetails: nil, onExit: {},
                             captionSettingsCenter: captionSettingsCenter,
                             captionSettingsName: captionSettingsName)
    }

    private func sub(_ id: String, language: String = "en") -> PlayerHost.ExternalSub {
        PlayerHost.ExternalSub(id: id, language: language,
                               url: URL(string: "https://subs.example/subtitle/\(id).srt")!)
    }

    // Waits for the utility-queue detach and its main-actor hop however long the machine's load makes them, bounded by
    // the time limit rather than a fixed number of polls (`MobileNativePlaybackTests` failed on exactly that budget).
    @Test("tvOS Aether dismissal uses the shared asynchronous AVPlayer retirement path", .timeLimit(.minutes(1)))
    func test_aetherDismissalRetiresRealPlayerOffTransaction() async throws {
        let backend = try AetherBackend()
        let player = AVPlayer()
        let item = AVPlayerItem(url: URL(string: "https://media.example/tvos-retired.mp4")!)
        player.replaceCurrentItem(with: item)
        let queue = AVPlayerRetirementQueue(delay: 0)
        let id = UUID()

        backend.retireForDismissal(id: id, playerOverride: player, retirementQueue: queue)
        #expect(player.currentItem === item, "dismissal must return before AVFoundation's detach barrier")
        while queue.isPending(id) { try? await Task.sleep(for: .milliseconds(2)) }

        #expect(!queue.isPending(id))
        #expect(player.currentItem == nil)
    }

    @Test("refreshing with nothing changed keeps the same menu; a real change rebuilds it")
    func test_menuRebuildsOnlyOnChange() throws {
        let host = try host()
        host.refreshTrackMenu()
        let built = try #require(host.transportBarCustomMenuItems.first)

        for _ in 0..<50 { host.refreshTrackMenu() }   // what an engine publisher re-emitting does
        #expect(host.transportBarCustomMenuItems.first === built, "identical inputs must not rebuild the menu")

        host.setSubtitleOptions(external: [sub("a")], allowedLanguages: [], maxPerLanguage: 3)
        #expect(host.transportBarCustomMenuItems.first !== built, "a new subtitle must rebuild the menu")
        #expect(host.transportBarCustomMenuItems.contains { ($0 as? UIMenu)?.title == "Subtitles" })

        let withSubtitle = try #require(host.transportBarCustomMenuItems.first)
        host.setSubtitleOptions(external: [sub("a")], allowedLanguages: [], maxPerLanguage: 3)
        #expect(host.transportBarCustomMenuItems.first === withSubtitle, "re-applying the same list is a no-op")
    }

    @Test("a selection change rebuilds the menu so the checkmark moves")
    func test_selectionChangeRebuilds() throws {
        let host = try host()
        let picked = sub("a")
        host.setSubtitleOptions(external: [picked], allowedLanguages: [], maxPerLanguage: 3)
        let before = try #require(host.transportBarCustomMenuItems.first)

        host.subtitleChoice = .external("a")
        host.refreshTrackMenu()

        #expect(host.transportBarCustomMenuItems.first !== before)
    }

    @Test("SwiftUI handing over a fresh Next Episode closure does not rebuild, and the newest one runs")
    func test_freshClosureKeepsMenuAndIsUsed() throws {
        let host = try host()
        var firstCalls = 0
        var secondCalls = 0
        host.onNextEpisode = { firstCalls += 1 }
        let built = try #require(host.transportBarCustomMenuItems.first)

        host.onNextEpisode = { secondCalls += 1 }   // updateUIViewController does this on every render
        #expect(host.transportBarCustomMenuItems.first === built, "a new closure must not rebuild the menu")

        let next = try #require(host.playbackMenuItems.compactMap { $0 as? UIAction }
            .first { $0.title == "Next Episode" })
        next.performWithSender(nil, target: nil)
        #expect((firstCalls, secondCalls) == (0, 1), "the row must call the handler current when it is chosen")

        host.onNextEpisode = nil
        #expect(host.transportBarCustomMenuItems.first !== built, "losing Next Episode must rebuild the menu")
    }

    @Test("the stream list is built once per candidate and ignores everything but its inputs")
    func test_liveStreamsDependsOnItsInputsOnly() {
        let urls = ["https://a.example/1", "https://a.example/2", "https://a.example/3", "https://a.example/4"]
            .map { URL(string: $0)! }
        let labels = [urls[0]: "Remux", urls[1]: "Remux", urls[2]: "WEB", urls[3]: "Dead"]
        var asked: [URL] = []
        let label: (URL) -> String = { labels[$0] ?? "" }
        let streams = PlayerView.liveStreams(candidates: urls, label: label, metadata: [:], isDead: { url in
            asked.append(url)
            return url == urls[3]
        })

        #expect(asked == urls, "each candidate is checked exactly once")
        #expect(streams.map(\.id) == [0, 2], "a repeated label and a dead stream drop out; ids stay the candidate index")
        #expect(streams == PlayerView.liveStreams(candidates: urls, label: label, metadata: [:],
                                                  isDead: { $0 == urls[3] }),
                "equal inputs give an equal list, so the host sees no change")
    }

    @Test("liveStreams filters Hearth dead streams by sourceOptionID and carries streamIdentity for decode memories")
    func test_liveStreams_carriesHearthIdentityAndFiltersDeadOption() {
        let store = DeadStreamStore(defaults: UserDefaults(suiteName: "live-streams-\(UUID())")!)
        let content = DeadStreamStore.contentKey(MediaIdentifier(99, .movie))
        let deadURL = URL(string: "https://hearth.invalid/option/opt-dead")!
        let liveURL = URL(string: "https://hearth.invalid/option/opt-live")!
        store.markDead(deadURL, content: content, filename: "Film.2025.mkv", sourceOptionID: "opt-dead")

        let options = [deadURL: "opt-dead", liveURL: "opt-live"]
        let streams = PlayerView.liveStreams(
            candidates: [deadURL, liveURL],
            label: { $0 == deadURL ? "Dead Option" : "Live Option" },
            metadata: [:],
            sourcePresentation: [deadURL, liveURL],
            identity: { url in DeadStreamStore.identity(url, filename: nil, sourceOptionID: options[url]) },
            isDead: { url in store.isDead(url, content: content, filename: nil, sourceOptionID: options[url]) }
        )
        #expect(streams.map(\.id) == [1])
        #expect(streams.first?.streamIdentity == "opt:opt-live")
    }

    @Test("the 30 Hz subtitle tick draws each cue once, not once per tick")
    func test_captionDrawnOncePerCue() throws {
        let host = try host()
        host.captions = [.init(text: "First line.", start: 10, end: 12),
                         .init(text: "Second line.", start: 12.5, end: 14)]
        for frame in 0..<(6 * 30) {   // six seconds of ticks from 9 s: on, off, on, off
            host.refreshSubtitle(at: 9 + Double(frame) / 30)
        }
        #expect(host.captionRenders == 4, "one draw per change of what covers the clock, not 180")
        #expect(host.subtitleLabel.isHidden)

        host.refreshSubtitle(at: 11)
        #expect(host.subtitleLabel.attributedText?.string == "First line.")
        #expect(!host.subtitleLabel.isHidden)
        let renders = host.captionRenders
        host.drawnCaptions = nil   // what the caption-style notification does
        host.refreshSubtitle(at: 11)
        #expect(host.captionRenders == renders + 1, "a new style redraws the same cue")
    }

    @Test("caption settings observer follows repeated player replacement and teardown")
    func test_captionSettingsObserverLifecycle() throws {
        let center = TrackingNotificationCenter()
        let name = Notification.Name("PlayerMainThreadTests.captionSettings")
        var current: PlayerHostController?

        for replacement in 0..<8 {
            let retired = current
            let retiredRenders = retired?.captionRenders
            if let retired {
                PlayerHost.dismantleUIViewController(retired, coordinator: ())
                #expect(center.activeRegistrations == 0,
                        "replacement \(replacement) must retire the previous registration first")
            }

            let next = try host(captionSettingsCenter: center, captionSettingsName: name)
            next.loadViewIfNeeded() // production viewDidLoad -> setUpSubtitleLabel registration
            next.captions = [.init(text: "Current", start: 0, end: 5)]
            next.refreshSubtitle(at: 0)
            #expect(center.activeRegistrations == 1,
                    "replacement \(replacement) must register through subtitle-label setup")
            next.startObservingCaptionSettings(center: center, name: name)
            next.startObservingCaptionSettings(center: center, name: name) // repeated setup must stay idempotent
            #expect(center.activeRegistrations == 1, "repeated setup must keep one owned registration")

            current = next

            let renders = next.captionRenders
            center.post(name: name, object: nil)
            center.post(name: name, object: nil)
            #expect(next.captionRenders == renders + 2,
                    "each settings change redraws the current cue once, without duplicate observers")
            #expect(retired?.captionRenders == retiredRenders,
                    "a replaced controller must receive no caption-settings events")
        }

        let retired = try #require(current)
        let renders = retired.captionRenders
        PlayerHost.dismantleUIViewController(retired, coordinator: ())
        PlayerHost.dismantleUIViewController(retired, coordinator: ()) // close/cancel is idempotent
        #expect(center.activeRegistrations == 0)
        #expect(center.registrations == 8)
        #expect(center.removals == 8, "each replacement and the final close remove exactly one token")
        center.post(name: name, object: nil)
        #expect(retired.captionRenders == renders, "dismantle must remove the final observer")
    }

    @Test("caption observation deinit removes its token when explicit teardown is skipped")
    func test_captionSettingsObserverDeinitRemovesToken() throws {
        let center = TrackingNotificationCenter()
        let name = Notification.Name("PlayerMainThreadTests.captionSettings.deinit")
        weak var retired: PlayerHostController?

        try autoreleasepool {
            var controller: PlayerHostController? = try host(captionSettingsCenter: center,
                                                             captionSettingsName: name)
            controller?.loadViewIfNeeded() // production registration; deliberately skip dismantle
            #expect(center.activeRegistrations == 1)
            retired = controller
            controller = nil
        }

        #expect(retired == nil, "NotificationCenter must not retain the retired player graph")
        #expect(center.registrations == 1)
        #expect(center.removals == 1, "CaptionSettingsObservation.deinit must remove the exact token")
        #expect(center.activeRegistrations == 0)
        center.post(name: name, object: nil)
    }

    @Test("a cue re-sent in the engine's next window keeps its sanitised text and takes the new timing")
    func test_resentCueReused() throws {
        let host = try host()
        host.applySubtitleCues([SubtitleCue(id: 7, startTime: 10, endTime: 12, body: .text("{\\an8}<i>Hello</i>"))])
        #expect(host.captions.map(\.text) == ["Hello"])

        host.applySubtitleCues([SubtitleCue(id: 7, startTime: 10, endTime: 11.5, body: .text("{\\an8}<i>Hello</i>")),
                                SubtitleCue(id: 8, startTime: 13, endTime: 14, body: .text("<b>There</b>"))])
        #expect(host.captions.map(\.text) == ["Hello", "There"])
        #expect(host.captions.first?.end == 11.5, "the window's latest timing wins")

        host.applySubtitleCues([SubtitleCue(id: 7, startTime: 10, endTime: 11.5, body: .text("Goodbye"))])
        #expect(host.captions.map(\.text) == ["Goodbye"], "a changed body under the same id is sanitised afresh")
    }

    @Test("the same metadata handed over on every render leaves the Info panel's items alone")
    func test_unchangedMetaDoesNotRebuildInfoPanel() throws {
        let host = try host()
        let item = AVPlayerItem(url: URL(string: "https://a.example/movie.mp4")!)
        host.player = AVPlayer(playerItem: item)
        var meta = PlayerMeta()
        meta.title = "Den"
        host.setMeta(meta)
        let built = item.externalMetadata
        #expect(built.contains { $0.identifier == .commonIdentifierTitle })

        item.externalMetadata = []   // a marker: any rebuild would put the title back
        for _ in 0..<20 { host.setMeta(meta) }
        #expect(item.externalMetadata.isEmpty, "an unchanged value must not rebuild the items")

        meta.episodeTitle = "Pilot"
        host.setMeta(meta)
        #expect(item.externalMetadata.count == 2, "a change does: the episode title, then the series line")
    }

    @Test("the Skip button's segment changes on entering and leaving it, not on every progress tick")
    func test_activeSkipChangesOnlyAtItsEdges() {
        let model = PlayerModel(candidates: [])
        model.skipSegments = SkipSegments([.intro: SkipSegment(kind: .intro, start: 60, end: 90)])
        let flag = ChangeFlag()
        var changes = 0
        func observe() { withObservationTracking { _ = model.activeSkip } onChange: { flag.set() } }
        observe()
        for quarter in 0..<(120 * 4) {   // two minutes of progress at the pump's 4 Hz
            model.progress = PlaybackProgress(time: Double(quarter) / 4, duration: 3600)
            if flag.take() {
                changes += 1
                observe()   // tracking is one-shot; re-arm for the next change
            }
        }
        #expect(model.activeSkip == nil)
        #expect(changes == 2, "into the intro, then out of it — a view reading it redraws twice, not 480 times")
    }

    @Test("Now Playing republishes the position on a seek or state change, not on every tick")
    func test_nowPlayingPositionOnlyOnNews() {
        let model = PlayerModel(candidates: [])
        let session = PlaybackMediaSession(item: .init(id: "x", showTitle: "Den", episodeTitle: nil, artworkURL: nil),
                                           model: model, nextEpisode: nil)
        let start = Date(timeIntervalSince1970: 1_000)
        model.state = .playing
        model.progress = PlaybackProgress(time: 100, duration: 3600)
        session.update(from: model, now: start)
        #expect(session.elapsed == 100)

        for tick in 1...40 {   // ten seconds of steady playback
            model.progress = PlaybackProgress(time: 100 + Double(tick) / 4, duration: 3600)
            session.update(from: model, now: start.addingTimeInterval(Double(tick) / 4))
        }
        #expect(session.elapsed == 100 && session.elapsedAt == start, "the system extrapolates steady playback")

        model.progress = PlaybackProgress(time: 600, duration: 3600)   // a seek
        session.update(from: model, now: start.addingTimeInterval(10.25))
        #expect(session.elapsed == 600)

        model.state = .paused
        session.update(from: model, now: start.addingTimeInterval(10.5))
        #expect(session.state == .paused && session.elapsedAt == start.addingTimeInterval(10.5))
    }
}

/// Set from an observation's `onChange` (which must be `Sendable`) and read back by the test.
private final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func set() { lock.withLock { fired = true } }

    func take() -> Bool {
        lock.withLock {
            defer { fired = false }
            return fired
        }
    }
}
