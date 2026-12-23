import AVKit
import DenKit
import Observation
import SwiftUI
import UIKit

/// Detail media shared with DenKit's trailer-resolution rules. Controls float over the picture, matching the web
/// detail hero; the page never grows a separate blue trailer button below the artwork.
struct MobileDetailTrailer: View {
    let state: MobileAppState
    let item: MediaItem
    let tmdbKey: String?
    let artworkURL: URL?
    let title: String
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var playback = MobileDetailTrailerPlayback()
    @State private var publicationFence = MobilePresentationPublicationFence()
    @State private var expanded = false
    /// Bumped by Retry so the resolution task runs again for the same title.
    @State private var retryToken = 0
    /// A Retry is an explicit request to play, so its next answer plays even where ambient autoplay is off.
    @State private var retryPending = false

    private var trailer: MobileTrailerCandidatePlayer? { playback.trailer }
    private var resolved: ResolvedTrailer { playback.resolved }
    private var audible: Bool { trailer?.audible ?? false }

    var body: some View {
        ZStack {
            MobileArtwork(url: artworkURL, title: title)
            if let trailer, !trailer.failed, !trailer.ended {
                MobileTrailerSurface(player: trailer.player)
                    .accessibilityLabel("Trailer")
            }
            LinearGradient(
                colors: [.clear, MobileTheme.background.opacity(0.35), MobileTheme.background],
                startPoint: .top, endPoint: .bottom
            )
            controls
        }
        // Keyed by the title alone. The TMDB key arrives with the detail bundle, after the trailer has usually
        // resolved; it only feeds the YouTube floor, which `trailer(for:)` discovers itself when it is absent.
        // Keying on it resolved every trailer twice and replaced the first player — fetching the master again
        // and dropping any sound or fullscreen the viewer had already turned on.
        .task(id: MobileDetailTrailerTaskKey(
            identity: "\(item.identifier)",
            active: presentationActivity.allowsWork,
            autoplay: autoplay,
            reduceMotion: reduceMotion,
            retry: retryToken
        )) {
            guard presentationActivity.allowsWork else {
                publicationFence.invalidate()
                playback.suspend()
                return
            }
            guard let publication = publicationFence.begin(presentationActivity) else { return }
            let identity = "\(item.identifier)"
            let explicitRetry = retryPending
            retryPending = false
            let ambientAllowed = explicitRetry || MobileDetailTrailerPolicy.allowsAmbient(
                autoplay: autoplay, reduceMotion: reduceMotion
            )
            if playback.reconcile(identity: identity, ambientAllowed: ambientAllowed) { return }
            playback.pause()
            MobilePresentationWorkAudit.record(.resolve, surface: "detail")
            let answer = await state.trailerAnswer(for: item.identifier, tmdbKey: tmdbKey)
            guard publicationFence.accepts(publication, activity: presentationActivity),
                  identity == "\(item.identifier)" else { return }
            playback.accept(
                answer.trailer, youtubeFallback: answer.youtubeFallback, identity: identity,
                ambientAllowed: ambientAllowed
            )
        }
        .onChange(of: trailer?.failed) { _, failed in
            guard failed == true else { return }
            playback.fallback(tmdbKey: tmdbKey)
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active {
                publicationFence.invalidate()
                playback.suspend()
            }
        }
        .onDisappear {
            publicationFence.invalidate()
            playback.suspend()
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { handleDoubleTap() })
        .fullScreenCover(isPresented: $expanded) {
            if let trailer {
                MobileFullscreenTrailer(
                    trailer: trailer, onClose: { expanded = false },
                    onDismiss: {
                        playback.endFullscreen(
                            ambientAllowed: MobileDetailTrailerPolicy.allowsAmbient(
                                autoplay: autoplay, reduceMotion: reduceMotion
                            ),
                            presentationActive: presentationActivity.allowsWork
                        )
                    }
                )
            }
        }
    }

    private var autoplay: Bool {
        state.pairedLibrarySession?.playbackPreferences?.autoplayTrailers ?? true
    }

    @ViewBuilder private var controls: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Spacer()
                // The hero falls back to the artwork quietly; the control that remains says why, and retries.
                if case .failed(let failure) = playback.state {
                    Text(Self.failureText(failure))
                        .font(.footnote)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .accessibilityHidden(true)
                    Button { retry() } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 46, height: 46)
                    }
                    .buttonStyle(.denGlassCircle)
                    .accessibilityLabel("Retry trailer")
                    .accessibilityHint(Self.failureText(failure))
                    .accessibilityIdentifier("mobile_trailer_retry")
                } else {
                switch resolved {
                case .inline:
                    Button {
                        playback.toggleSound()
                    } label: {
                        Image(systemName: audible ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .frame(width: 46, height: 46)
                    }
                    .buttonStyle(.denGlassCircle)
                    .accessibilityLabel(audible ? "Mute trailer" : "Unmute trailer")
                    Button {
                        expandIfPossible()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .frame(width: 46, height: 46)
                    }
                    .buttonStyle(.denGlassCircle)
                    .accessibilityLabel("Trailer fullscreen")
                case .youtube(let key):
                    Button { openYouTube(key) } label: {
                        Image(systemName: "play.fill").frame(width: 46, height: 46)
                    }
                    .buttonStyle(.denGlassCircle)
                    .accessibilityLabel("Watch trailer")
                case .none, .unreachable:
                    EmptyView()
                }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 34)
        }
    }

    private static func failureText(_ failure: TrailerFailure) -> String {
        switch failure {
        case .discovery: String(localized: "The trailer couldn’t be loaded.")
        case .delivery: String(localized: "The trailer couldn’t be played.")
        case .handoff: String(localized: "The trailer couldn’t be opened.")
        }
    }

    /// A refused external open is retried as itself; everything else re-resolves from scratch (the remembered
    /// answer is forgotten first, so an expired capability is not replayed) and plays once it lands.
    private func retry() {
        if case .youtube(let key) = resolved, playback.handoffFailed {
            openYouTube(key)
            return
        }
        playback.reset()
        Task {
            await state.forgetTrailer(for: item.identifier)
            retryPending = true
            retryToken &+= 1
        }
    }

    private func openYouTube(_ key: String) {
        var parts = URLComponents(string: "https://www.youtube.com/watch")
        parts?.queryItems = [URLQueryItem(name: "v", value: key)]
        guard let url = parts?.url else { return }
        openURL(url) { accepted in
            Task { @MainActor in playback.markHandoff(failed: !accepted) }
        }
    }

    private func expandIfPossible() {
        guard playback.beginFullscreen() else { return }
        expanded = true
    }

    private func handleDoubleTap() {
        switch MobileDetailTrailerInteraction.doubleTapAction(resolved: resolved, hasInlinePlayer: trailer != nil) {
        case .fullscreen, .prepareFullscreen:
            expandIfPossible()
        case .openYouTube(let key):
            openYouTube(key)
        case .none:
            break
        }
    }
}

private struct MobileDetailTrailerTaskKey: Hashable {
    let identity: String
    let active: Bool
    let autoplay: Bool
    let reduceMotion: Bool
    let retry: Int
}

/// Small mobile presentation wrapper around every direct trailer candidate. A resolved first URL can still be
/// geoblocked, expired, or use a decoder the device rejects; advancing here preserves the resolver's ordered
/// alternates instead of turning that one bad URL into a false "no trailer" result.
@MainActor
@Observable
final class MobileTrailerCandidatePlayer {
    let player = AVPlayer()
    private(set) var failed = false
    private(set) var ended = false
    /// Whether the viewer asked to hear this trailer. Ambient playback is always silent: only an explicit unmute
    /// or fullscreen turns sound on, and suspension (leaving the page) turns it back off.
    private(set) var audible = false
    /// The selection is DenKit's, shared with the tvOS trailer player: refused URLs skipped, failures refused,
    /// portrait videos passed over.
    private var candidateCursor: TrailerCandidateCursor
    private let repeats: Bool
    private let auditSurface: String
    private let audioSession: MobileAudioSessionOwnership
    private var audioSessionLease: UUID?
    private var generation = 0
    private var wantsPlayback = false
    private var statusObservation: NSKeyValueObservation?
    private var keepUpObservation: NSKeyValueObservation?
    private var didEndToken: (any NSObjectProtocol)?
    private var mediaSelectionTask: Task<Void, Never>?
    private var shapeTask: Task<Void, Never>?

    /// The candidate loaded now, or nil once every one was passed over.
    var currentCandidate: URL? { candidateCursor.current }

#if DEBUG
    var beforeMediaSelectionLoad: (() async -> Void)?
#endif

    init(
        candidates: [URL], repeats: Bool = false, auditSurface: String = "detail",
        audioSession: MobileAudioSessionOwnership = .shared
    ) {
        // A candidate that already failed this session is not asked again; none left reads as failed.
        candidateCursor = TrailerCandidateCursor(candidates: candidates)
        self.repeats = repeats
        self.auditSurface = auditSurface
        self.audioSession = audioSession
        player.isMuted = true
        // Ambient trailers never choose subtitles from the device's language/accessibility preferences. The
        // fullscreen AVKit controller still exposes its native subtitle menu for an explicit selection.
        player.appliesMediaSelectionCriteriaAutomatically = false
        // Progressive trailer files can briefly exhaust their initial buffer; native waiting resumes the same
        // candidate when delivery catches up, as on tvOS. A stall is not a reason to try another candidate.
        player.automaticallyWaitsToMinimizeStalling = true
    }

    isolated deinit {
        if let didEndToken { NotificationCenter.default.removeObserver(didEndToken) }
        if let audioSessionLease { audioSession.release(audioSessionLease) }
    }

    /// Sound is a playback claim. An audible trailer holds the shared `.playback` audio session — the process
    /// default, `.soloAmbient`, is silenced by the Ring/Silent switch, so an unmuted trailer played no sound on a
    /// phone in silent mode — and gives it back once it is quiet, paused or finished so other audio can resume.
    func setAudible(_ value: Bool) {
        audible = value
        player.isMuted = !value
        reconcileAudioSession()
    }

    private func reconcileAudioSession() {
        let wantsSession = audible && wantsPlayback
        if wantsSession, audioSessionLease == nil {
            audioSessionLease = audioSession.acquire()
        } else if !wantsSession, let audioSessionLease {
            self.audioSessionLease = nil
            audioSession.release(audioSessionLease)
        }
    }

    func play() {
        if !wantsPlayback { MobilePresentationWorkAudit.record(.play, surface: auditSurface) }
        wantsPlayback = true
        reconcileAudioSession()
        guard player.currentItem != nil else {
            loadCurrent()
            return
        }
        if ended {
            ended = false
            let expected = generation
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self, expected == self.generation else { return }
                    self.resumeIfReady()
                }
            }
            return
        }
        resumeIfReady()
    }

    func pause() {
        if wantsPlayback { MobilePresentationWorkAudit.record(.pause, surface: auditSurface) }
        wantsPlayback = false
        player.pause()
        reconcileAudioSession()
    }

    /// Presentation suspension is stronger than a user pause: it stops asset preparation and releases decoder /
    /// buffer ownership, while retaining the resolved candidate and index for a lazy restart on return. A trailer
    /// left for another page comes back silent, like the web hero.
    func suspend() {
        if wantsPlayback { MobilePresentationWorkAudit.record(.pause, surface: auditSurface) }
        wantsPlayback = false
        setAudible(false)
        tearDownPresentation()
    }

    private func tearDownPresentation() {
        generation &+= 1
        mediaSelectionTask?.cancel()
        mediaSelectionTask = nil
        shapeTask?.cancel()
        shapeTask = nil
        statusObservation = nil
        keepUpObservation = nil
        if let didEndToken { NotificationCenter.default.removeObserver(didEndToken) }
        didEndToken = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        ended = false
    }

    private func loadCurrent() {
        guard let url = candidateCursor.current else {
            tearDownPresentation()
            wantsPlayback = false
            reconcileAudioSession()
            failed = true
            return
        }
        generation += 1
        let expected = generation
        ended = false
        MobilePresentationWorkAudit.record(.prepare, surface: auditSurface)
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 1
        configureMediaSelection(for: item, expected: expected)
        inspectShape(of: item, expected: expected)
        observeReadiness(of: item, expected: expected)
        observeEnd(of: item, expected: expected)
        player.replaceCurrentItem(with: item)
    }

#if DEBUG
    var retainsItemPreparation: Bool {
        player.currentItem != nil || mediaSelectionTask != nil || shapeTask != nil
            || statusObservation != nil || keepUpObservation != nil
            || didEndToken != nil
    }
#endif

    private func configureMediaSelection(for item: AVPlayerItem, expected: Int) {
        mediaSelectionTask?.cancel()
#if DEBUG
        let beforeMediaSelectionLoad = beforeMediaSelectionLoad
#endif
        mediaSelectionTask = Task { [weak self, weak item] in
#if DEBUG
            await beforeMediaSelectionLoad?()
#endif
            guard !Task.isCancelled, self?.generation == expected, let item else { return }
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  !Task.isCancelled, let self, expected == self.generation else { return }
            item.select(nil, in: group)
        }
    }

    /// A portrait candidate is a sliver in the landscape hero: pass over it, as tvOS does.
    private func inspectShape(of item: AVPlayerItem, expected: Int) {
        shapeTask?.cancel()
        shapeTask = Task { [weak self] in
            let shape = await TrailerCandidateCursor.shape(of: item.asset)
            guard !Task.isCancelled, let self, expected == self.generation, shape == .portrait else { return }
            self.advance(expected: expected)
        }
    }

    private func observeReadiness(of item: AVPlayerItem, expected: Int) {
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, expected == self.generation else { return }
                switch item.status {
                case .readyToPlay: self.resumeIfReady()
                case .failed:
                    self.advance(expected: expected, refusing: true)
                case .unknown: break
                @unknown default: break
                }
            }
        }
        keepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            guard item.isPlaybackLikelyToKeepUp else { return }
            Task { @MainActor in
                guard let self, expected == self.generation else { return }
                self.resumeIfReady()
            }
        }
    }

    private func observeEnd(of item: AVPlayerItem, expected: Int) {
        if let didEndToken { NotificationCenter.default.removeObserver(didEndToken) }
        didEndToken = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, expected == self.generation else { return }
                switch MobileTrailerPlaybackPolicy.endAction(repeats: self.repeats, wantsPlayback: self.wantsPlayback) {
                case .restart:
                    self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                        Task { @MainActor in
                            guard let self, expected == self.generation else { return }
                            self.resumeIfReady()
                        }
                    }
                case .revealArtwork:
                    self.wantsPlayback = false
                    self.ended = true
                    self.player.pause()
                    self.reconcileAudioSession()
                }
            }
        }
    }

    /// Move to the next candidate: `refusing` for a failed item, not for a portrait one.
    private func advance(expected: Int, refusing: Bool = false) {
        guard expected == generation else { return }
        shapeTask?.cancel()
        shapeTask = nil
        if refusing { candidateCursor.refuseCurrent() } else { candidateCursor.skipCurrent() }
        loadCurrent()
        resumeIfReady()
    }

    private func resumeIfReady() {
        guard wantsPlayback, !failed, player.currentItem?.status == .readyToPlay,
              player.timeControlStatus != .playing else { return }
        player.playImmediately(atRate: 1)
    }
}
