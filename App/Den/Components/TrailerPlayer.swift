import AVFoundation
import AVKit
import CoreMedia
import DenKit
import Observation
import SwiftUI
import UIKit

/// Owns ONE muted trailer player that also backs a fullscreen view: the SAME `AVPlayer` keeps playing
/// (unmuted) as it expands, so there's no reload. The hero plays the trailer through **once** (muted) and,
/// when it ends, `ambientEnded` flips so the hero fades out to the still artwork. Fullscreen returns to Detail
/// after one play. Whichever `AVPlayerLayer` most recently claims the player renders it (hero when collapsed,
/// fullscreen when expanded); the hero reclaims on collapse (see `PlayerLayerView`).
@MainActor
@Observable
final class TrailerPlayerModel {
    let player = AVQueuePlayer()
    /// The candidates, best-first (den-reel returns alternates). We play the first that is BOTH playable and
    /// landscape, advancing past a portrait or failed one — so the billboard never shows a tall-sliver
    /// trailer, and den-reel can skip its slow landscape probe (the client picks landscape here instead).
    /// The selection itself is DenKit's, shared with the iOS trailer player.
    private var candidateCursor = TrailerCandidateCursor(candidates: [])
    /// The currently-playing candidate — so a handoff can rebuild the player elsewhere without re-resolving.
    private(set) var url = URL(string: "about:blank")!
    /// Bumped per candidate load; an async orientation/status callback bails if it's for a superseded item.
    private var generation = 0
    private var startAt: Double = 0
    /// Whether a loaded item should play: false for a trailer prepared paused, and after `pause()`.
    private var wantsPlayback = true
    private var didEndToken: (any NSObjectProtocol)?
    private var statusObs: NSKeyValueObservation?
    @ObservationIgnored private var playingObs: NSKeyValueObservation?
    /// Called on the main actor each time the player starts playing — how the billboard learns its slide's trailer
    /// is under way before it prepares the neighbours'.
    @ObservationIgnored var onPlaying: (() -> Void)?
    /// Every ordered inline candidate failed or was portrait. Detail uses this one terminal edge to reveal the
    /// resolver's external fallback; ordinary billboard owners may leave it unset and simply reveal artwork.
    @ObservationIgnored var onExhausted: (() -> Void)? {
        didSet { notifyExhaustionIfNeeded() }
    }
    private var exhaustionNotified = false
    /// True while the fullscreen cover is showing (drives unmute + the hero's render reclaim on collapse).
    private var expanded = false
    /// Fullscreen owns its presentation, so the model calls back when one-shot playback finishes and Detail
    /// can dismiss the cover. Kept out of observation: changing the action has no visual state of its own.
    @ObservationIgnored private var fullscreenEndAction: (() -> Void)?
    /// The ambient (hero) trailer has played through and stopped — the hero fades out to the still artwork.
    /// Reset when the user plays it again.
    private(set) var ambientEnded = false
    /// The inline trailer resolved but won't actually play (404 / geoblocked / bad codec — the
    /// `AVPlayerItem` failed). The detail page disables the Trailer button when this flips, so a broken
    /// trailer becomes a dead button instead of expanding into a black fullscreen.
    private(set) var failed = false
    /// True once the source is confirmed to already carry a clean-aperture (`clap`) crop — the trailer
    /// service (den-reel) bakes it so `AVPlayerLayer` strips the letterbox at the source. When set, the
    /// ambient view must NOT add its own zoom crop, or it double-crops into real picture. Stays false for
    /// legacy un-clapped caches, which keep the manual zoom. Resolved async from the video track's format.
    private(set) var contentPreCropped = false
    /// What `releaseUnderCover()` let go, so `restoreAfterCover()` can load it again where it stopped.
    private var released: Released?
    private struct Released {
        let candidateCursor: TrailerCandidateCursor
        let at: Double
        let ended: Bool
    }

    /// A single known-good URL (e.g. a hero→detail handoff of the already-playing, already-landscape trailer).
    convenience init(url: URL, startAt: Double) {
        self.init(candidates: [url], startAt: startAt)
    }

    convenience init(candidates: [URL], startAt: Double) {
        self.init()
        load(candidates: candidates, startAt: startAt, play: true)
    }

    /// A player with no item yet; `load` gives it one.
    init() {
        player.isMuted = true
        player.actionAtItemEnd = .none
        // These are remote, progressively delivered files. Keep AVPlayer's automatic waiting enabled: with it
        // disabled, exhausting the tiny initial buffer changes the player to `.paused` and it will not resume by
        // itself. That presented one quick frame in the billboard, then froze until fullscreen re-enabled waiting.
        player.automaticallyWaitsToMinimizeStalling = true
        playingObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            guard player.timeControlStatus == .playing else { return }
            Task { @MainActor in self?.onPlaying?() }
        }
    }

    /// Swap in another trailer on this same player: the billboard hands one player from slide to slide instead
    /// of building one per slide. `play: false` prepares it paused (buffered, ready for `resume()`).
    func load(candidates: [URL], startAt: Double, play: Bool) {
        // Callers pass a non-empty list; a candidate that already failed this session is not asked again.
        candidateCursor = TrailerCandidateCursor(candidates: candidates)
        released = nil
        self.startAt = startAt
        wantsPlayback = play
        ambientEnded = false
        failed = false
        exhaustionNotified = false
        contentPreCropped = false
        guard candidateCursor.current != nil else {
            // Every candidate already failed: show the artwork rather than the previous slide's item.
            generation += 1
            statusObs = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
            markExhausted()
            return
        }
        loadCurrent()
    }

    /// Load the cursor's current candidate: (re)arm the status + end observers for THIS item, kick off the
    /// orientation/pre-crop read, and start playing. Called on init and on each advance.
    private func loadCurrent() {
        guard let url = candidateCursor.current else { return }
        generation += 1
        let gen = generation
        self.url = url
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 1
        player.replaceCurrentItem(with: item)
        // A URL that resolved but won't actually play (404/geoblocked/bad codec) fails here → advance to the
        // next candidate; only when they're exhausted does `failed` flip so the button/ambient fall back.
        statusObs = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            DenLog.shared.warning(.player,
                "ambient trailer candidate FAILED: \(item.error?.localizedDescription ?? "unknown") — \(url.absoluteString)")
            Task { @MainActor in self?.advance(from: gen, refusing: true) }
        }
        if let didEndToken { NotificationCenter.default.removeObserver(didEndToken) }
        didEndToken = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            // The observer is delivered on OperationQueue.main; spell that promise for Swift's actor checker.
            MainActor.assumeIsolated {
                guard let self else { return }
                // A trailer is one-shot on both surfaces. Fullscreen returns to Detail; inline fades back to the
                // artwork. Restarting here made an explicit full-length watch roll into an endless loop (#51).
                self.player.pause()
                self.ambientEnded = true
                if self.expanded { self.fullscreenEndAction?() }
            }
        }
        detectOrientationAndPreCrop(item, generation: gen)
        seek(to: startAt)   // skip the studio-logo / black intro
        if wantsPlayback { player.play() } else { player.pause() }
    }

    /// Advance to the next candidate: `refusing` for a failed item, not for a portrait one. Ignores a callback
    /// from a superseded item; flips `failed` when no playable-landscape candidate remains.
    private func advance(from gen: Int, refusing: Bool = false) {
        guard gen == generation else { return }   // a newer load already superseded this item
        let next = refusing ? candidateCursor.refuseCurrent() : candidateCursor.skipCurrent()
        if next != nil {
            loadCurrent()
        } else {
            markExhausted()
        }
    }

    private func markExhausted() {
        failed = true
        notifyExhaustionIfNeeded()
    }

    private func notifyExhaustionIfNeeded() {
        guard failed, !exhaustionNotified, let onExhausted else { return }
        exhaustionNotified = true
        onExhausted()
    }

    /// A **portrait** trailer plays as a tall sliver on the landscape billboard, so advance past it. A landscape
    /// one whose clean aperture already trims the letterbox (a baked `clap`) flips `contentPreCropped`, so the
    /// ambient view drops its own zoom crop. Runs on the main actor (the model is `@MainActor`).
    private func detectOrientationAndPreCrop(_ item: AVPlayerItem, generation gen: Int) {
        Task { [weak self] in
            let shape = await TrailerCandidateCursor.shape(of: item.asset)
            guard let self, gen == self.generation else { return }   // superseded while loading
            switch shape {
            case .portrait: self.advance(from: gen)
            case .landscape(let preCropped): self.contentPreCropped = preCropped
            case nil: break
            }
        }
    }

    /// Enter fullscreen: always from the trailer's first frame — the ambient runs muted in the background
    /// from `startAt` (the logo-skip offset), so continuing its playhead dropped the user seconds in and
    /// read as the trailer jumping ahead.
    /// Stay muted until the fullscreen layer shows a frame — `unmuteForFullscreen()`.
    func expand(onEnd: @escaping () -> Void) {
        fullscreenEndAction = onEnd
        restart()
        expanded = true
        player.automaticallyWaitsToMinimizeStalling = true
    }

    /// Play the trailer from its first frame — how fullscreen opens, and the transport's "Play from Start".
    func restart() {
        ambientEnded = false
        wantsPlayback = true
        seek(to: 0)
        player.play()
    }

    /// The fullscreen layer has a frame on screen: start the audio here so it lines up with the video.
    func unmuteForFullscreen() {
        guard expanded else { return }
        player.isMuted = false
    }

    /// Return to the hero: re-mute, but keep the playhead where it was so the hero continues seamlessly from
    /// where fullscreen left off. Automatic waiting remains enabled so a network stall resumes on its own.
    func collapse() {
        expanded = false
        fullscreenEndAction = nil
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = true
    }

    /// The current playhead in seconds (0 if not yet a valid time) — used to hand the position to the
    /// detail page so it continues from here.
    var currentSeconds: Double {
        let time = player.currentTime().seconds
        return time.isFinite ? time : startAt
    }

    /// Pause and keep the item buffered (the hero pages away but keeps the player warm in its cache).
    func pause() {
        wantsPlayback = false
        player.pause()
    }

    /// Resume a cached player when its page comes back — instant, since it's already buffered.
    func resume() {
        wantsPlayback = true
        if !ambientEnded { player.play() }
    }

    private func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// The full-screen player is covering this trailer: drop its item, not only pause it. A trailer left decoding
    /// under the player was the one thing every black-picture start had in common on the Apple TV (2026-11-18 and
    /// 2026-11-20): the film played with sound and subtitles while its layer never became ready for display.
    func releaseUnderCover() {
        guard released == nil, player.currentItem != nil else { return }
        released = Released(candidateCursor: candidateCursor, at: currentSeconds, ended: ambientEnded)
        generation += 1   // a status/orientation callback for the dropped item is now stale
        statusObs = nil
        if let didEndToken { NotificationCenter.default.removeObserver(didEndToken); self.didEndToken = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    /// The cover is gone: load the released trailer again at the position it had. One that had played through is
    /// loaded paused, so the hero stays on the artwork and the Trailer button can still expand it.
    func restoreAfterCover() {
        guard let released else { return }
        self.released = nil
        candidateCursor = released.candidateCursor
        startAt = released.at
        if released.ended { wantsPlayback = false }
        loadCurrent()
    }

    func teardown() {
        released = nil
        wantsPlayback = false
        onPlaying = nil
        onExhausted = nil
        statusObs = nil
        if let didEndToken { NotificationCenter.default.removeObserver(didEndToken); self.didEndToken = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

/// A UIView whose backing layer is an `AVPlayerLayer` bound to a shared player. `reclaim` forces the layer
/// to re-take rendering — needed because two layers share one player, and the fullscreen layer steals the
/// render while expanded; on collapse the hero passes `reclaim: true` to take it back.
struct PlayerLayerView: UIViewRepresentable {
    /// Optional so the layer can be mounted BEFORE the player resolves — the ambient hero keeps this view
    /// permanently in its background and just swaps the player in on resolve, so a late trailer never
    /// structurally inserts a UIView into the ScrollView (which knocked focus/scroll on landing).
    let player: AVPlayer?
    var gravity: AVLayerVideoGravity = .resizeAspect
    var reclaim: Bool = false
    var onFirstFrame: (() -> Void)?

    func makeUIView(context: Context) -> PlayerLayerUIView {
        PlayerLayerUIView(player: player, gravity: gravity, onFirstFrame: onFirstFrame)
    }
    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        uiView.update(player: player, reclaim: reclaim)
    }
}

final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    // Safe: `layerClass` above guarantees the backing layer is an AVPlayerLayer.
    // swiftlint:disable:next force_cast
    private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    private let onFirstFrame: (() -> Void)?
    private var readyObs: NSKeyValueObservation?
    private var announced = false
    private var wasReclaim = false

    init(player: AVPlayer?, gravity: AVLayerVideoGravity, onFirstFrame: (() -> Void)?) {
        self.onFirstFrame = onFirstFrame
        super.init(frame: .zero)
        playerLayer.videoGravity = gravity
        playerLayer.player = player
        // KVO may call back off the main thread, so the answer is read here and acted on on the main actor,
        // where `announced` lives.
        readyObs = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.announced else { return }
                self.announced = true
                self.onFirstFrame?()
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(player: AVPlayer?, reclaim: Bool) {
        // Just came back from a state that had another layer rendering the shared player: force a re-take
        // (nil→player) so this layer starts rendering again. Also the mount-then-resolve path: a nil player
        // is swapped for the real one here (no view insertion) once the trailer resolves.
        if reclaim && !wasReclaim {
            playerLayer.player = nil
            playerLayer.player = player
        } else if playerLayer.player !== player {
            playerLayer.player = player
        }
        wasReclaim = reclaim
    }
}

/// Fullscreen, unmuted, full-length view of the SAME trailer player — now with the native tvOS transport
/// (scrub timeline, play/pause, ±10s skip) from a bare `AVPlayerViewController`. Menu collapses back to the
/// muted ambient hero, where the layer reclaims the render.
struct TrailerFullscreenView: View {
    let model: TrailerPlayerModel
    let onDismiss: () -> Void

    var body: some View {
        TrailerTransportView(model: model)
            .accessibilityIdentifier("trailer_player")
            .ignoresSafeArea()
            // A fullScreenCover doesn't dismiss on Menu by default; catch it on the wrapper (once the
            // transport controls are hidden) and collapse — same mechanism the movie player uses.
            .onExitCommand(perform: onDismiss)
    }
}

/// A stripped `AVPlayerViewController` for the trailer: the standard Apple TV transport (touch-surface scrub,
/// play/pause, skip) fed the SAME shared trailer `AVPlayer`, unmuted, plus a "Play from Start" item (the
/// trailer can be entered mid-way from the ambient hero). No stream/subtitle/audio menus — a trailer is a
/// single track. On teardown the player is released so the ambient hero's layer reclaims it.
struct TrailerTransportView: UIViewControllerRepresentable {
    let model: TrailerPlayerModel

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = model.player
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        // Transport-bar items render as ICON buttons (a title alone shows nothing); match the movie
        // player's weight so it reads clearly on the focus pill.
        let config = UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        controller.transportBarCustomMenuItems = [
            UIAction(title: "Play from Start",
                     image: UIImage(systemName: "gobackward", withConfiguration: config)) { _ in
                Task { @MainActor in model.restart() }
            },
        ]
        // The shared player is already mid-playback behind the hero (muted); unmute now that it's foreground.
        model.unmuteForFullscreen()
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== model.player { controller.player = model.player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        // Release the shared player so the ambient hero's `PlayerLayerView` can reclaim the render on collapse.
        controller.player = nil
    }
}

/// A one-shot handoff of an in-flight ambient trailer (URL + playhead) from the featured billboard to the
/// detail page, so opening a title continues its trailer at the same timestamp instead of restarting.
@MainActor
final class TrailerHandoff {
    struct Payload { let id: MediaIdentifier; let url: URL; let startAt: Double }
    private var pending: Payload?

    func offer(id: MediaIdentifier, url: URL, at seconds: Double) {
        pending = Payload(id: id, url: url, startAt: seconds)
    }

    /// Forget any pending handoff: it belongs to the profile session that offered it.
    func discard() { pending = nil }

    /// Consume the handoff only if it's for `id` (one-shot; a stale one for another title is ignored).
    func take(_ id: MediaIdentifier) -> Payload? {
        guard let payload = pending, payload.id == id else { return nil }
        pending = nil
        return payload
    }
}
