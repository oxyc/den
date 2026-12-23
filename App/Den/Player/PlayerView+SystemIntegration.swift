import DenKit
import SwiftUI

/// One lookup at a time, owned through its final callback. Cancellation advances the generation as well as cancelling
/// the task because discovery/source clients can finish normally after cancellation while unwinding shared work.
@MainActor
final class TVNextEpisodeRequest {
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?

    var isRunning: Bool { task != nil }

    @discardableResult
    func start(
        resolve: @escaping @MainActor () async -> BingeCoordinator.NextUp,
        receive: @escaping @MainActor (BingeCoordinator.NextUp) -> Void
    ) -> Bool {
        guard task == nil else { return false }
        generation &+= 1
        let expected = generation
        task = Task { @MainActor [weak self] in
            let outcome = await resolve()
            guard let self, self.generation == expected, !Task.isCancelled else { return }
            self.task = nil
            receive(outcome)
        }
        return true
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }
}

extension PlayerView {
    func startSharePlay(_ activity: DenWatchActivity) {
        guard let claim = routeID.flatMap(router.claimPlaybackForNextEpisode) else { return }
        let started = sharePlayRequest.start(
            activate: { await DenSharePlayCenter.shared.activate(activity) },
            stillOwnsPlayer: { router.ownsPlayback(claim) },
            receive: { sharePlayNotice = SharePlayActivationNotice($0) }
        )
        if started { sharePlayNotice = nil }
    }

    var sharePlayNoticeBinding: Binding<Bool> {
        Binding(
            get: { sharePlayNotice != nil },
            set: { if !$0 { sharePlayNotice = nil } }
        )
    }

    var nowPlayingFailureBinding: Binding<Bool> {
        Binding(
            get: { mediaSession?.presentsPrimaryActivationFailure == true },
            set: { presented in
                mediaSession?.setPrimaryActivationFailurePresented(presented)
            }
        )
    }

    var sharePlayNoticeTitle: String {
        switch sharePlayNotice {
        case .failed: AppLocalization.string("Couldn’t start Watch Together", locale: locale)
        case .unavailable, nil: AppLocalization.string("Watch Together unavailable", locale: locale)
        }
    }

    var sharePlayNoticeMessage: String {
        switch sharePlayNotice {
        case .unavailable:
            AppLocalization.string("Start or join a FaceTime call, then try again.", locale: locale)
        case .failed:
            AppLocalization.string("Den couldn’t start Watch Together. Try again.", locale: locale)
        case nil:
            ""
        }
    }

    /// The system Next command and the native transport button share the same binge handoff.
    func playNextEpisode(_ model: PlayerModel) {
        guard let claim = routeID.flatMap(router.claimPlaybackForNextEpisode) else { return }
        nextEpisodeRequest.start(
            resolve: { await binge?.nextUpNow() ?? .finale },
            receive: { outcome in
                guard router.ownsPlayback(claim) else { return }
                switch outcome {
                case .ready(var next):
                    next.isAutoAdvance = false
                    persistProgress(final: true)
                    router.queueAutoAdvance(next, after: finalProgressReceipt, owning: claim)
                    model.stop(); binge?.cancel(); dismiss()
                case .finale:
                    model.toastMessage = AppLocalization.string("No next episode", locale: locale)
                case .unaired(let airDate):
                    let date = airDate.formatted(
                        .dateTime.month(.abbreviated).day().year().locale(locale)
                    )
                    model.toastMessage = AppLocalization.format(
                        "Next episode airs %@", locale: locale, arguments: [date]
                    )
                case .noSources(_, let episode):
                    model.toastMessage = AppLocalization.format(
                        "No sources for episode %lld", locale: locale, arguments: [Int64(episode)]
                    )
                case .lookupFailed:
                    model.toastMessage = AppLocalization.string("Couldn’t check for the next episode.", locale: locale)
                }
            }
        )
    }

    var nowPlayingItem: PlaybackMediaSession.Item {
        let identifier = contentKey ?? "play-\(playTraceID)"
        let artwork = app.images.still(episodeStillPath, .w300)
            ?? app.images.backdrop(seriesItem?.backdropPath, .w780)
            ?? app.images.poster(seriesItem?.posterPath, .w500)
        return PlaybackMediaSession.Item(id: identifier, showTitle: title ?? "Den",
                                         episodeTitle: fetchedEpisode?.name ?? episodeTitle,
                                         artworkURL: artwork)
    }

    var sharePlayActivity: DenWatchActivity? {
        guard DenSharePlayCenter.isEnabled, let mediaID else { return nil }
        return DenWatchActivity(tmdbID: mediaID.id.rawValue, mediaType: mediaID.mediaType.rawValue,
                                title: title ?? "Den", episodeTitle: fetchedEpisode?.name ?? episodeTitle,
                                season: seasonNumber, episode: episodeNumber)
    }

    func installSystemMediaSession(for model: PlayerModel, presentationActive: Bool) {
        installPlaybackStopHook(on: model)
        let session = PlaybackMediaSession.shared
        session.begin(item: nowPlayingItem, model: model,
                      nextEpisode: isEpisodePlay ? { playNextEpisode(model) } : nil,
                      presentationActive: presentationActive)
        mediaSession = session
        if let activity = sharePlayActivity { DenSharePlayCenter.shared.updateIfSharing(activity) }
    }

    func syncMediaSession() {
        guard let model else { return }
        mediaSession?.update(from: model)
    }

    func handlePlaybackScenePhase(_ phase: ScenePhase) {
        mediaSession?.setPrimaryActivationPresentationActive(phase == .active)
        guard phase != .active else {
            if !pictureInPictureActive { Task { await model?.returnedToForeground() } }
            return
        }
        persistProgress(playing: pictureInPictureActive && model?.state == .playing)
        guard !pictureInPictureActive else { return }
        model?.pauseForBackground(background: phase == .background)
    }

    /// After `model.stop()`: the audio session is released once nothing renders into it.
    func endSystemMediaSession() {
        mediaSession?.end(for: model)
        PlaybackAudioSession.deactivate()
    }
}
