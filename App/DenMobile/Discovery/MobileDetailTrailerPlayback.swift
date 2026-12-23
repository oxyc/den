import AVKit
import DenKit
import Observation
import SwiftUI
import UIKit

/// Keeps resolution separate from AVFoundation preparation. Ambient policy changes reuse the resolved answer,
/// while an explicit fullscreen or unmute action can still lazily prepare the same inline trailer.
@MainActor
@Observable
final class MobileDetailTrailerPlayback {
    private(set) var resolved: ResolvedTrailer = .none
    private(set) var trailer: MobileTrailerCandidatePlayer?
    private var loadedIdentity: String?
    /// Where an `.inline` answer hands off when none of its candidates plays (`TrailerAnswer.youtubeFallback`).
    private var youtubeFallback: String?
    /// Every direct candidate failed and there is no YouTube floor: a delivery failure, not "no trailer".
    private(set) var deliveryFailed = false
    /// The external YouTube open was refused.
    private(set) var handoffFailed = false

    /// What the detail media shows, classified by the shared DenKit rule. Before the first answer the page has
    /// nothing to claim, so it reads as ready (and renders no control, since `resolved` starts at `.none`).
    var state: TrailerSurfaceState {
        .classify(resolved: loadedIdentity == nil ? nil : resolved,
                  deliveryFailed: deliveryFailed, handoffFailed: handoffFailed)
    }

    func markHandoff(failed: Bool) { handoffFailed = failed }

    /// Retire the player and the remembered answer, so the next resolution pass starts from nothing.
    func reset() {
        trailer?.suspend()
        trailer = nil
        resolved = .none
        loadedIdentity = nil
        youtubeFallback = nil
        deliveryFailed = false
        handoffFailed = false
    }

    func reconcile(identity: String, ambientAllowed: Bool) -> Bool {
        guard loadedIdentity == identity else { return false }
        if ambientAllowed {
            explicitPlayer()?.play()
        } else {
            trailer?.suspend()
        }
        return true
    }

    /// Fullscreen continues the same player (and its buffered item), with sound.
    func beginFullscreen() -> Bool {
        guard let player = explicitPlayer() else { return false }
        player.setAudible(true)
        player.play()
        return true
    }

    func endFullscreen(ambientAllowed: Bool, presentationActive: Bool) {
        trailer?.setAudible(false)
        reconcileAfterExplicitPlayback(ambientAllowed: ambientAllowed, presentationActive: presentationActive)
    }

    /// The inline speaker: sound on starts playback; sound off leaves a playing trailer playing.
    func toggleSound() {
        guard let player = explicitPlayer() else { return }
        player.setAudible(!player.audible)
        if player.audible { player.play() }
    }

    func accept(_ answer: ResolvedTrailer, youtubeFallback: String? = nil, identity: String, ambientAllowed: Bool) {
        trailer?.suspend()
        trailer = nil
        resolved = answer
        self.youtubeFallback = youtubeFallback
        loadedIdentity = identity
        deliveryFailed = false
        handoffFailed = false
        if ambientAllowed { explicitPlayer()?.play() }
    }

    func explicitPlayer() -> MobileTrailerCandidatePlayer? {
        if let trailer { return trailer }
        guard case .inline(let candidates) = resolved, !candidates.isEmpty else { return nil }
        let player = MobileTrailerCandidatePlayer(candidates: candidates, auditSurface: "detail")
        trailer = player
        return player
    }

    func pause() { trailer?.pause() }

    func suspend() { trailer?.suspend() }

    func reconcileAfterExplicitPlayback(ambientAllowed: Bool, presentationActive: Bool) {
        guard presentationActive else {
            trailer?.suspend()
            return
        }
        if ambientAllowed { trailer?.play() } else { trailer?.suspend() }
    }

    /// Every candidate failed: hand off to the add-on's own YouTube id, else the TMDB key.
    func fallback(tmdbKey: String?) {
        trailer?.suspend()
        trailer = nil
        let youtube = youtubeFallback ?? tmdbKey
        resolved = youtube.map(ResolvedTrailer.youtube) ?? .none
        // Candidates were supplied but none played, and there is no YouTube floor to hand off to.
        deliveryFailed = youtube == nil
    }
}

enum MobileTrailerPlaybackPolicy {
    enum EndAction: Equatable { case restart, revealArtwork }

    static func endAction(repeats: Bool, wantsPlayback: Bool) -> EndAction {
        repeats && wantsPlayback ? .restart : .revealArtwork
    }
}

/// AVKit's inline player adds a second set of transport controls. The web detail hero has only Den's two floating
/// circles, so the embedded surface deliberately renders the player layer without system chrome. Fullscreen keeps
/// the native player controls where scrubbing and AirPlay belong.
struct MobileTrailerSurface: UIViewRepresentable {
    let player: AVPlayer
    var onFirstFrame: (@MainActor @Sendable () -> Void)?

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer?.videoGravity = .resizeAspectFill
        view.configure(player: player, onFirstFrame: onFirstFrame)
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        view.configure(player: player, onFirstFrame: onFirstFrame)
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
        private var readyObservation: NSKeyValueObservation?
        private var reported = false

        func configure(player: AVPlayer, onFirstFrame: (@MainActor @Sendable () -> Void)?) {
            guard playerLayer?.player !== player || readyObservation == nil else { return }
            playerLayer?.player = player
            reported = false
            readyObservation = playerLayer?.observe(
                \.isReadyForDisplay, options: [.initial, .new]
            ) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                Task { @MainActor in
                    guard let self, !self.reported else { return }
                    self.reported = true
                    onFirstFrame?()
                }
            }
        }
    }
}
