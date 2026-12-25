import DenKit
import SwiftUI

/// The series "next up" play path — the same source-resolution + resume rules as the Continue hero
/// (`playEpisode`), kept beside it rather than in the view body.
extension DetailView {
    /// The episode everything in the actions row acts on: Play, the Sources list, and the labels that
    /// name a coordinate.
    ///
    /// This is the series' entry on the Continue Watching row — the episode the hero and Home's card offer — and
    /// NOT `state().nextUp`, the first unwatched episode in series order, which keeps pointing at any early gap
    /// left by watching out of order. Nor is it a second policy question asked from the last-played episode alone:
    /// that one could not see a series watched only through tracker flags, and resumed a mark opened for a second
    /// after a later finish, so the page offered another episode than the row. One entry, read from the row.
    func nextUp(_ detail: MediaDetail) -> (season: Int, episode: Int) {
        Self.nextUp(detail, entry: app.watchedProjection.continueEntry(detail.identifier))
    }

    /// `nextUp` from the row's entry for the series: that entry's episode, else the first aired one.
    static func nextUp(_ detail: MediaDetail, entry: EpisodeProgressStore.Entry?) -> (season: Int, episode: Int) {
        AppModel.seriesEpisode(continuing: entry?.coord, seasons: detail.seasons, lastAired: detail.lastEpisodeToAir)
    }

    /// The Continue hero's target for the row's entry: resume it part-way, else play it next.
    static func continueTarget(_ entry: EpisodeProgressStore.Entry) -> ContinueTarget {
        ContinueTarget(episode: entry.coord, resumeFraction: entry.fraction, kind: entry.fraction > 0 ? .resume : .next)
    }

    /// What the series' Sources streams were resolved for: the title, and for a series the episode `nextUp` names.
    func seriesStreamsKey(_ detail: MediaDetail) -> String {
        guard detail.identifier.mediaType == .tv, !detail.seasons.isEmpty else { return "\(detail.identifier)" }
        let up = nextUp(detail)
        return "\(detail.identifier) S\(up.season)E\(up.episode)"
    }

    func playSeriesNext(_ bundle: DetailBundle, decision: ProfilePolicyDecision,
                        allowCinemaRecordings: Bool = false) async {
        guard decision.allows else { return }
        let detail = bundle.detail
        let progress = app.episodeProgress
        guard decision.allows else { return }
        let (season, episode) = nextUp(detail)
        // With the reason, so a press that couldn't ask anyone doesn't claim the episode has no source.
        guard let resolution = await decision.resolved({
            if allowCinemaRecordings {
                return await app.sources.resolveCinemaRecordings(for: detail.identifier,
                                                                 season: season, episode: episode)
            }
            return await app.sources.resolveSources(for: detail.identifier, season: season, episode: episode)
        }) else { return }
        if case .onlyCinemaRecordings = resolution {
            cinemaRecovery = .seriesNext
            return
        }
        guard let resolved = resolution.playable else {
            notice = resolution.playNotice(noSource: "No source found for S\(season)E\(episode).")
            return
        }
        let headerMap = resolved.proxyHeaderMap
        // Next-up is the first unwatched episode; if that's a part-watched one, resume its exact position.
        guard decision.allows else { return }
        let startAt = progress.resumeSeconds(series: detail.identifier, season: season, episode: episode)
        // Resume on the source last watched for this episode — a saved position only means the same thing
        // in the same release.
        let chosen = progress.chosenStream(series: detail.identifier, season: season, episode: episode)
        let ordered = SourcePlaybackEligibility.playableSources(in: progress.prioritizingSourceAffinity(
            resolved, series: detail.identifier, episodeStreamID: chosen
        ))
        guard !ordered.isEmpty else {
            notice = "No playable source is available for S\(season)E\(episode)."
            return
        }
        let candidates = ordered.map(\.stream.url)
        guard decision.allows else { return }
        router.play(PlayRoute(candidates: candidates, startAt: startAt,
                              title: "\(detail.title) · S\(season)E\(episode)",
                              mediaID: detail.identifier, seasonNumber: season,
                              episodeNumber: episode, seriesItem: detail.asItem,
                              episodeStillPath: nil, bingeGroup: ordered.first?.stream.behaviorHints.bingeGroup,
                              headers: headerMap, streamLabels: ordered.streamLabelMap,
                              streamMetadata: ordered.streamMetadataMap,
                              streamPresentations: ordered.streamPresentationMap,
                              streamControls: ordered.streamControlMap,
                              hearthPlaybackSources: ordered.hearthPlaybackSourceMap,
                              hearthPlaybackReadiness: ordered.hearthPlaybackReadinessMap,
                              streamBingeGroups: ordered.streamBingeGroupMap,
                              firstSourceIsViewers: chosen != nil,
                              expectedRuntime: PlayRoute.runtimeSeconds(minutes: detail.runtime)))
    }
}
