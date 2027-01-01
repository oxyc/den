import DenKit
import Foundation

extension ProfileSession {
    /// A Kid's "two episodes, then stop", counted in the Kid's own defaults; nil for every other profile.
    var episodeLimit: EpisodeLimit? {
        mode == .kid ? EpisodeLimit(preferences.storageDefaults) : nil
    }
}

extension PlayerView {
    /// Tell the Kid's episode limit what this play has come to, with each saved position: that something is playing, and
    /// that the episode is finished by the rule that marks it watched.
    func noteEpisodeLimit(_ profile: ProfileSession?, fraction: Double, playing: Bool) {
        guard let limit = profile?.episodeLimit else { return }
        if playing { limit.played() }
        guard EpisodeLimit.isEpisode(mediaID, addon: addonVideo, isLive: addonIsLive), let routeID,
              let episode = contentKey ?? addonVideo?.storageKey,
              fraction >= (addonVideo == nil ? LibraryRecord.watchedThreshold : 0.9) else { return }
        limit.finished(episode, play: routeID, resumed: startAt > 0)
    }
}
