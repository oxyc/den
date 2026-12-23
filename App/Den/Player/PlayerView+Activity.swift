import DenKit
import Foundation

extension PlayerView {
    func preparePlaybackActivitySession() async {
        guard activitySession == nil, !addonIsLive else { return }
        if progressTarget == nil {
            progressTarget = PlaybackProgressTarget(app.activeProfile, subject: mediaID)
        }
        guard let target = progressTarget, let profile = target.profile, profile.mode != .visitor else { return }
        let profileID = profile.identity.rawValue

        guard let session = await buildPlaybackActivitySession(profileID: profileID, target: target),
              activitySession == nil, target.isCurrent else { return }
        activitySession = session
        let playerModel = model
        profile.runtime.onInvalidation { [weak session, weak playerModel] in
            session?.end(
                positionSeconds: playerModel?.progress.time ?? 0,
                durationSeconds: playerModel?.progress.duration ?? 0
            )
        }
        if let playerModel, playerModel.state == .playing {
            session.emitPlay(
                positionSeconds: playerModel.progress.time,
                durationSeconds: playerModel.progress.duration
            )
        }
    }

    private func buildPlaybackActivitySession(
        profileID: String,
        target: PlaybackProgressTarget
    ) async -> AddonPlaybackActivitySession? {
        if let video = addonVideo {
            return AddonPlaybackActivitySession(
                service: app.addonActivity,
                profileID: profileID,
                policyCheck: { target.isCurrent },
                content: video.content,
                video: video,
                locator: .addonVideo(video)
            )
        }
        guard let mediaID,
              app.addonActivity.hasEnabledAddon(profileID: profileID, scope: .player)
                  || app.addonActivity.hasEnabledAddon(profileID: profileID, scope: .library),
              let imdbID = await app.resolveIMDbID(for: mediaID), !imdbID.isEmpty,
              !Task.isCancelled, target.isCurrent else { return nil }
        let content = AddonContentIdentity.tmdb(mediaID)
        let video: AddonVideoIdentity
        let locator: AddonActivityLocator
        if let season = seasonNumber, let episode = episodeNumber {
            video = AddonVideoIdentity(content: content, id: "episode:\(season):\(episode)")
            locator = .tmdbEpisode(imdbID: imdbID, season: season, episode: episode)
        } else {
            video = AddonVideoIdentity(content: content, id: "movie")
            locator = .tmdbMovie(imdbID: imdbID, includeVideo: true)
        }
        return AddonPlaybackActivitySession(
            service: app.addonActivity,
            profileID: profileID,
            policyCheck: { target.isCurrent },
            content: content,
            video: video,
            locator: locator
        )
    }

    func emitActivityState(_ state: AddonActivityProgressState) {
        guard let session = activitySession, let model else { return }
        session.emitProgress(
            state: state,
            positionSeconds: model.progress.time,
            durationSeconds: model.progress.duration,
            force: state != .playing
        )
    }

    func emitActivityPeriodicProgress() {
        guard let session = activitySession, let model, model.state == .playing else { return }
        session.emitProgress(
            state: .playing,
            positionSeconds: model.progress.time,
            durationSeconds: model.progress.duration
        )
    }

    func finishPlaybackActivity(completed: Bool) {
        guard let session = activitySession else { return }
        activitySession = nil
        let position = model?.progress.time ?? 0
        let duration = model?.progress.duration ?? 0
        if completed {
            session.emitCompletion(positionSeconds: position, durationSeconds: duration)
        } else {
            session.end(positionSeconds: position, durationSeconds: duration)
        }
    }
}
