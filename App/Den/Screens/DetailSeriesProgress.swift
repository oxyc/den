import DenKit
import Observation

/// What the Detail page shows of a series' episodes: the season played last (the season tabs' default) and the
/// watched tally against what has aired (Play vs Resume). Continue, Play and Sources read the series' Continue
/// Watching entry instead (`WatchedProjection.continueEntry`).
struct SeriesProgressSnapshot: Equatable {
    var latestSeason: Int?
    var state: SeriesWatchState
}

/// The Detail page's series state, worked out once per change to the episode store rather than several times per
/// render, and published only when it differs. The page reads it instead of the store, so it does not observe every
/// episode: a progress save for another series, or one that changes nothing shown here, redraws nothing on it.
@MainActor
@Observable
final class DetailSeriesProgress {
    private struct Series: Equatable {
        let id: MediaIdentifier
        let seasons: [Season]
        let lastAired: EpisodeCoord?
    }

    /// Bumped when the snapshot changes; reading it is what makes the page redraw.
    private var revision = 0
    @ObservationIgnored private var held: (series: Series, snapshot: SeriesProgressSnapshot)?
    @ObservationIgnored private weak var store: EpisodeProgressStore?
    /// The pending re-read of the store after it changed. Readable so a test can await it.
    @ObservationIgnored private(set) var following: Task<Void, Never>?

    /// The series' state, computed on first ask and kept current from then on.
    func snapshot(_ detail: MediaDetail, in store: EpisodeProgressStore) -> SeriesProgressSnapshot {
        _ = revision
        let series = Series(id: detail.identifier, seasons: detail.seasons, lastAired: detail.lastEpisodeToAir)
        if let held, held.series == series, self.store === store { return held.snapshot }
        let snapshot = store.seriesProgress(series.id, seasons: series.seasons, lastAired: series.lastAired)
        let newStore = self.store !== store
        held = (series, snapshot)
        self.store = store
        // Follow the store from outside this render: arming here would make the page observe the store after all.
        if newStore { scheduleFollow() }
        return snapshot
    }

    private func scheduleFollow() {
        following = Task { @MainActor [weak self] in self?.follow() }
    }

    private func follow() {
        guard let store else { return }
        withObservationTracking {
            _ = store.saved
        } onChange: { [weak self] in
            // Fires on the main actor (the store is main-actor state) before the change lands; re-read after it.
            MainActor.assumeIsolated { self?.scheduleFollow() }
        }
        refresh()
    }

    /// Recompute against the store as it is now; publish only a different answer.
    private func refresh() {
        guard let store, let held else { return }
        let snapshot = store.seriesProgress(held.series.id, seasons: held.series.seasons,
                                            lastAired: held.series.lastAired)
        guard snapshot != held.snapshot else { return }
        self.held = (held.series, snapshot)
        revision &+= 1
    }
}
