import Foundation

public extension AddonActivityService {
    /// Remove cached settings and queued activity for any profile absent from `liveProfileIDs`.
    func purgeProfiles(keeping liveProfileIDs: Set<String>) {
        let stale = Set(consents.keys).union(queues.keys).filter { key in
            guard let profileID = key.split(separator: "|", maxSplits: 1).first.map(String.init) else { return true }
            return !liveProfileIDs.contains(profileID)
        }
        removeKeys(stale)
    }

    /// Remove all cached consent settings and queued activity (e.g. when forgetting a household).
    func purgeAll() {
        clearAllState()
    }

    /// Translate locally originated `PendingPush` library mutations (`save`, `remove`, `watched`, `unwatched`)
    /// into neutral addon activity events. Resolves TMDB → IMDb asynchronously only when at least one
    /// library-scope addon is enabled for `profileID`, never blocking local mutations.
    func capturePendingPushes(
        _ pushes: [PendingPush],
        profileID: String,
        policyAllowed: Bool = true,
        policyAllowedForTitle: (@MainActor (MediaIdentifier) -> Bool)? = nil,
        resolveIMDb: @escaping @Sendable (MediaIdentifier) async -> String?
    ) {
        guard policyAllowed, hasEnabledAddon(profileID: profileID, scope: .library), !pushes.isEmpty else {
            return
        }
        let actionable = pushes.filter { $0.kind != .rating }
        guard !actionable.isEmpty else { return }
        let previous = captureTailTask
        captureTailTask = Task { [weak self] in
            await previous?.value
            var imdbCache: [MediaIdentifier: String?] = [:]
            for push in actionable {
                let imdb: String?
                if let cached = imdbCache[push.id] {
                    imdb = cached
                } else {
                    let fetched = await resolveIMDb(push.id)
                    imdbCache[push.id] = fetched
                    imdb = fetched
                }
                guard let self, let imdb, !imdb.isEmpty else { continue }
                let allowed = policyAllowed && (policyAllowedForTitle?(push.id) ?? true)
                guard allowed else { continue }
                self.captureSinglePendingPush(push, imdbID: imdb, profileID: profileID)
            }
        }
    }

    /// Translate locally originated `TrackerEvent`s (from episode/series watched cascades) into neutral addon activity.
    func captureTrackerEvents(
        _ events: [TrackerEvent],
        profileID: String,
        policyAllowed: Bool = true,
        policyAllowedForTitle: (@MainActor (MediaIdentifier) -> Bool)? = nil,
        resolveIMDb: @escaping @Sendable (MediaIdentifier) async -> String?
    ) {
        guard policyAllowed, hasEnabledAddon(profileID: profileID, scope: .library), !events.isEmpty else {
            return
        }
        let pushes = (try? events.flatMap { try $0.pushes(current: $0.after) }) ?? []
        capturePendingPushes(
            pushes, profileID: profileID, policyAllowed: policyAllowed,
            policyAllowedForTitle: policyAllowedForTitle, resolveIMDb: resolveIMDb
        )
    }

    /// Explicit Den completion: records `progress(stopped)` followed by video-specific `watched` (`activity-events-v1` §2).
    @discardableResult
    func captureCompletion(
        profileID: String,
        video: AddonVideoIdentity,
        locator: AddonActivityLocator,
        positionMillis: UInt64 = 0,
        durationMillis: UInt64 = 0,
        eventPrefix: String,
        policyAllowed: Bool = true,
        occurredAt: UInt64? = nil
    ) -> [AddonActivityEvent] {
        let timestamp = occurredAt ?? currentTimeMillis()
        let stopped = capture(
            profileID: profileID, policyAllowed: policyAllowed,
            kind: .progress, content: video.content, video: video, locator: locator,
            state: .stopped, positionMillis: positionMillis, durationMillis: durationMillis,
            eventID: "\(eventPrefix):stop", occurredAt: timestamp
        )
        let watched = capture(
            profileID: profileID, policyAllowed: policyAllowed,
            kind: .watched, content: video.content, video: video, locator: locator,
            eventID: "\(eventPrefix):watched", occurredAt: timestamp
        )
        return stopped + watched
    }

    /// Multi-video library action (e.g. mark season/series watched or unwatched): emits one stable
    /// ordered event per video so every upstream request stays below the 100-video bound.
    @discardableResult
    func captureEpisodes(
        profileID: String,
        content: AddonContentIdentity,
        imdbID: String,
        episodes: [EpisodeCoord],
        watched: Bool,
        mutationID: String = UUID().uuidString,
        policyAllowed: Bool = true,
        occurredAt: UInt64? = nil
    ) -> [AddonActivityEvent] {
        let timestamp = occurredAt ?? currentTimeMillis()
        let kind: AddonActivityKind = watched ? .watched : .unwatched
        var emitted: [AddonActivityEvent] = []
        for episode in episodes {
            let video = AddonVideoIdentity(content: content, id: "episode:\(episode.season):\(episode.episode)")
            let locator = AddonActivityLocator.tmdbEpisode(
                imdbID: imdbID, season: episode.season, episode: episode.episode
            )
            emitted += capture(
                profileID: profileID, policyAllowed: policyAllowed,
                kind: kind, content: content, video: video, locator: locator,
                eventID: "\(mutationID):\(episode.season):\(episode.episode):\(kind.rawValue)",
                occurredAt: timestamp
            )
        }
        return emitted
    }

    private func captureSinglePendingPush(_ push: PendingPush, imdbID: String, profileID: String) {
        let content = AddonContentIdentity.tmdb(push.id)
        let occurredAt = AddonActivityEvent.nowMillis(date: push.at)
        let baseEventID = push.eventID ?? "\(push.id.mediaType.rawValue):\(push.id.id.rawValue):\(occurredAt)"
        switch push.kind {
        case .list:
            let kind: AddonActivityKind = push.added ? .save : .remove
            let locator: AddonActivityLocator = push.id.mediaType == .tv
                ? .tmdbSeries(imdbID: imdbID)
                : .tmdbMovie(imdbID: imdbID, includeVideo: false)
            capture(
                profileID: profileID, policyAllowed: true,
                kind: kind, content: content, video: nil, locator: locator,
                eventID: "\(baseEventID):\(kind.rawValue)", occurredAt: occurredAt
            )
        case .watched, .unwatched:
            let kind: AddonActivityKind = push.kind == .watched ? .watched : .unwatched
            if let season = push.season, let episode = push.episode {
                let video = AddonVideoIdentity(content: content, id: "episode:\(season):\(episode)")
                let locator = AddonActivityLocator.tmdbEpisode(imdbID: imdbID, season: season, episode: episode)
                capture(
                    profileID: profileID, policyAllowed: true,
                    kind: kind, content: content, video: video, locator: locator,
                    eventID: "\(baseEventID):\(season):\(episode):\(kind.rawValue)", occurredAt: occurredAt
                )
            } else {
                let locator: AddonActivityLocator = push.id.mediaType == .tv
                    ? .tmdbSeries(imdbID: imdbID)
                    : .tmdbMovie(imdbID: imdbID, includeVideo: false)
                capture(
                    profileID: profileID, policyAllowed: true,
                    kind: kind, content: content, video: nil, locator: locator,
                    eventID: "\(baseEventID):\(kind.rawValue)", occurredAt: occurredAt
                )
            }
        case .rating:
            break
        }
    }
}
