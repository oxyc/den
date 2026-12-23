import AVKit
import DenKit
import Foundation

/// Playback diagnostics for the host controller — split out so `PlayerHostController` stays about driving
/// the transport, and to keep it under its length gate.
extension PlayerHostController {
    /// Record responder-chain entry before Den consumes anything or forwards it to AVKit. UIKit exposes
    /// the logical press type, not whether it came from Siri Remote, an iPhone remote, or HDMI-CEC.
    func recordRemotePressEntry(_ presses: Set<UIPress>) {
        let kinds = presses.map { Self.remotePressName($0.type) }.sorted().joined(separator: ",")
        lastRemotePressUptime = ProcessInfo.processInfo.systemUptime
        lastRemotePressKinds = kinds.isEmpty ? "none" : kinds
        DenLog.shared.info(.player,
                           "play[\(playTraceID)] remote press entered: \(lastRemotePressKinds)")
        onRemoteInput?()
    }

    /// One line per native rate notification. No media identity, URL, error text, or participant details
    /// are included. Media position is deliberately omitted; the rate reason, engine state and nearby input
    /// distinguish lifecycle and control faults without publishing viewing progress.
    func logNativeRateChange(rate: Float, timeControlStatus: AVPlayer.TimeControlStatus,
                             reason: AVPlayer.RateDidChangeReason?) {
        let nearbyPress: String
        if let lastRemotePressUptime {
            let age = ProcessInfo.processInfo.systemUptime - lastRemotePressUptime
            nearbyPress = age >= 0 && age <= 30
                ? "\(lastRemotePressKinds)@\(String(format: "%.2f", age))s"
                : "none"
        } else {
            nearbyPress = "none"
        }
        DenLog.shared.info(
            .player,
            "play[\(playTraceID)] native rate changed: reason=\(Self.nativeRateReason(reason)) "
                + "rate=\(String(format: "%.2f", rate)) "
                + "timeControl=\(Self.timeControlName(timeControlStatus)) "
                + "scene=\(Self.sceneStateName(viewIfLoaded?.window?.windowScene?.activationState)) "
                + "engine=\(safeEngineStateName()) nearbyPress=\(nearbyPress)"
        )
    }

    private static func nativeRateReason(_ reason: AVPlayer.RateDidChangeReason?) -> String {
        guard let reason else { return "missing" }
        switch reason {
        case .setRateCalled: return "setRateCalled"
        case .setRateFailed: return "setRateFailed"
        case .audioSessionInterrupted: return "audioSessionInterrupted"
        case .appBackgrounded: return "appBackgrounded"
        default: return "other(\(reason.rawValue))"
        }
    }

    private static func timeControlName(_ status: AVPlayer.TimeControlStatus) -> String {
        switch status {
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        case .playing: return "playing"
        @unknown default: return "unknown"
        }
    }

    private static func sceneStateName(_ state: UIScene.ActivationState?) -> String {
        switch state {
        case .foregroundActive: return "foregroundActive"
        case .foregroundInactive: return "foregroundInactive"
        case .background: return "background"
        case .unattached: return "unattached"
        case nil: return "none"
        @unknown default: return "unknown"
        }
    }

    private func safeEngineStateName() -> String {
        switch engine.state {
        case .idle: return "idle"
        case .loading: return "loading"
        case .playing: return "playing"
        case .paused: return "paused"
        case .seeking: return "seeking"
        case .ended: return "ended"
        case .error: return "error"
        }
    }

    private static func remotePressName(_ type: UIPress.PressType) -> String {
        switch type {
        case .upArrow: return "up"
        case .downArrow: return "down"
        case .leftArrow: return "left"
        case .rightArrow: return "right"
        case .select: return "select"
        case .menu: return "menu"
        case .playPause: return "playPause"
        case .pageUp, .pageDown, .tvRemoteOneTwoThree, .tvRemoteFourColors:
            return extendedRemotePressName(type)
        @unknown default: return "other"
        }
    }

    private static func extendedRemotePressName(_ type: UIPress.PressType) -> String {
        switch type {
        case .pageUp: return "pageUp"
        case .pageDown: return "pageDown"
        case .tvRemoteOneTwoThree: return "tvRemoteOneTwoThree"
        case .tvRemoteFourColors: return "tvRemoteFourColors"
        default: return "other"
        }
    }

    /// AVKit draws its scrubber, its length and its own spinner from the ITEM's duration — not from the
    /// engine's. So a source the engine times correctly (`duration resolved: 5313s`) can still present as
    /// unscrubbable: no length, no fast-forward, a permanent spinner. Those are two different facts and
    /// only one of them was ever logged.
    func logItemTiming() {
        guard !loggedItemTiming else { return }
        if itemSeenAt == nil { itemSeenAt = Date() }
        // The case this first missed entirely. On the software render path the engine publishes NO
        // AVPlayer, so there is no native transport to draw a scrubber or a length from — the picture is
        // its own layer and AVKit shows a spinner over nothing. That is indistinguishable, from the
        // outside, from a source that failed to load, and it explains "no duration, can't fast-forward".
        guard let item = player?.currentItem else {
            guard Date().timeIntervalSince(itemSeenAt ?? Date()) > 15 else { return }
            loggedItemTiming = true
            DenLog.shared.info(.player, "transport: NO AVPlayer (engine route "
                               + "\(String(describing: engine.videoRoute))) — software render has no native "
                               + "transport: no scrubber, no length · engine duration "
                               + (engine.duration > 0 ? "known" : "unknown"))
            return
        }
        let numeric = item.duration.isNumeric
        guard numeric || Date().timeIntervalSince(itemSeenAt ?? Date()) > 15 else { return }
        loggedItemTiming = true
        let length = numeric ? "known" : "indefinite"
        let seekable = item.seekableTimeRanges.isEmpty ? "no" : "yes"
        DenLog.shared.info(.player, "transport item: duration \(length) · seekable \(seekable) · engine duration "
                           + (engine.duration > 0 ? "known" : "unknown"))
    }

    /// The software render path has no native transport: AVKit holds no player, so it offers no scrubber
    /// and no length, and paints its own loading spinner over a picture that is playing perfectly well.
    /// Hiding the transport outright fixed the spinner and removed play/pause, restart and the stream
    /// picker with it. So it is hidden while watching and summoned by any button press instead — the
    /// controls that DO work stay reachable, and nothing sits over the picture the rest of the time.
    func setNativeTransportMissing(_ missing: Bool) {
        nativeTransportMissing = missing
        transportHideTask?.cancel()
        showsPlaybackControls = !missing
        // Den's transport exists only for the path AVKit can't describe; on the native route AVKit's own
        // scrubber is the better one and two would be worse than either.
        softwareTransport.isHidden = true
        if missing { installSoftwareTransport() }
        if missing {
            // "No AVPlayer" — not "software path". The engine nils its player between loads, so this
            // fires on the native route too, moments before the new player arrives. Reading it as a
            // route verdict is misleading: a session logged it four times and then hardware-decoded.
            DenLog.shared.info(.player, "no AVPlayer yet — transport hidden until a button is pressed")
        }
    }

    /// Show the transport, then put it away again after a few idle seconds. Each press restarts the clock.
    func revealTransportBriefly() {
        showsPlaybackControls = true
        if nativeTransportMissing { softwareTransport.isHidden = false }
        transportHideTask?.cancel()
        transportHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self, self.nativeTransportMissing else { return }
            self.showsPlaybackControls = false
            self.softwareTransport.isHidden = true
        }
    }

    /// Put Den's transport over the picture, once. Idempotent — the route flag flips more than once per
    /// session (the engine nils its player between loads).
    func installSoftwareTransport() {
        guard softwareTransport.superview == nil, let host = contentOverlayView ?? view else { return }
        host.addSubview(softwareTransport)
        NSLayoutConstraint.activate([
            softwareTransport.leadingAnchor.constraint(equalTo: host.safeAreaLayoutGuide.leadingAnchor,
                                                       constant: 60),
            softwareTransport.trailingAnchor.constraint(equalTo: host.safeAreaLayoutGuide.trailingAnchor,
                                                        constant: -60),
            // Above where AVKit draws its own controls, so the two read as one stack rather than collide.
            softwareTransport.bottomAnchor.constraint(equalTo: host.safeAreaLayoutGuide.bottomAnchor,
                                                      constant: -160),
        ])
    }

    /// Redraw Den's transport from the clock. Called from the same 30 Hz tick the subtitles use.
    func refreshSoftwareTransport() {
        guard nativeTransportMissing, !softwareTransport.isHidden else { return }
        softwareTransport.update(position: engine.clock.sourceTime, duration: engine.duration,
                                 isPaused: engine.state == .paused)
    }

    /// Keep the transport up for as long as playback is paused, and put it away once it resumes.
    ///
    /// Summoning it on a button press only covers the Siri Remote: the iPhone remote drives playback
    /// through the system's media commands, which never reach `pressesBegan`, so pausing from a phone
    /// paused the video and left no controls at all. A pause is the moment controls are wanted, whatever
    /// pressed it — so drive them from the STATE rather than from any one input path.
    func syncTransportWithPause() {
        guard nativeTransportMissing else { return }
        let paused = { if case .paused = engine.state { return true } else { return false } }()
        defer { wasPausedForTransport = paused }
        if paused, !wasPausedForTransport {
            transportHideTask?.cancel()
            showsPlaybackControls = true
        } else if !paused, wasPausedForTransport {
            revealTransportBriefly()   // resumed: leave them a moment, then clear the picture
        }
    }
}
