import DenKit
import Foundation
import SwiftUI

/// Calls `onTick` as the playhead moves, from a view that is the only reader of `model.progress`. The
/// position changes several times a second; keeping that read here means a tick re-evaluates this
/// zero-size view and nothing else on the player screen.
struct PlayerProgressWatcher: View {
    let model: PlayerModel
    let onTick: (PlaybackProgress) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: model.progress.time) { _, _ in onTick(model.progress) }
    }
}

/// The profile session that admitted a play. Progress belongs to the viewer who started it, so it is written to that
/// session's stores and only while the session is still live: a switch (or a fenced recovery) that lands before the
/// cover finishes dismissing must not move the old viewer's position into the new viewer's library.
@MainActor
final class PlaybackProgressTarget {
    weak var profile: ProfileSession?
    private weak var admittedLibrary: LibraryModel?
    private weak var admittedEpisodes: EpisodeProgressStore?
    private let fence: ProfileRuntimeFence
    private let presentationLease: LibraryModel.PresentationLease?

    init(_ profile: ProfileSession, subject: MediaIdentifier? = nil) {
        self.profile = profile
        admittedLibrary = profile.library
        admittedEpisodes = profile.episodeProgress
        fence = profile.runtime.fence
        presentationLease = subject.flatMap(profile.library.presentationLease)
    }

    var isCurrent: Bool {
        guard fence.isCurrent, let profile, let admittedLibrary, let admittedEpisodes,
              profile.library === admittedLibrary, profile.episodeProgress === admittedEpisodes else { return false }
        guard let presentationLease else { return true }
        return admittedLibrary.permitsPresentation(presentationLease)
    }

    var episodes: EpisodeProgressStore? { isCurrent ? admittedEpisodes : nil }
    var library: LibraryModel? { isCurrent ? admittedLibrary : nil }
    var lease: LibraryModel.PresentationLease? { presentationLease }

    /// Sync the session's log now, past the debounce: a play or pause is what another device's remote shows.
    func deliverNow() {
        guard isCurrent else { return }
        profile?.librarySync?.scheduleSync(immediately: true)
    }
}

typealias TVFinalReceiptPersistence = @MainActor @Sendable (
    @escaping @MainActor @Sendable () async -> Bool
) async -> Bool

/// The exact final position and authority needed after a player presentation has gone. Its target keeps only weak
/// store/profile references and a generation fence; no PlayerModel, backend, engine, audio session, stream inventory,
/// subtitles or binge coordinator can be retained by recovery.
@MainActor
final class DismissedPlaybackReceipt {
    enum Outcome: Equatable { case accepted, rejected, superseded, authorityLost }

    let id = UUID()
    private let target: PlaybackProgressTarget
    private let mediaID: MediaIdentifier
    private let season: Int?
    private let episode: Int?
    private let seriesItem: MediaItem?
    private let episodeStillPath: String?
    private let chosenStreamID: String?
    private let progress: Double
    private let seconds: Double
    private let expectedViewing: Int
    private let desiredViewing: Int
    private let persistReceipt: TVFinalReceiptPersistence
    private var attemptTask: Task<Outcome, Never>?
    /// Acceptance is final for this immutable receipt. A next-episode lookup can finish after the original save;
    /// remembering that result lets its handoff prove durability without repeating the store read on the close path.
    private var terminalOutcome: Outcome?

    init(target: PlaybackProgressTarget, mediaID: MediaIdentifier,
         season: Int?, episode: Int?, seriesItem: MediaItem?, episodeStillPath: String?,
         chosenStreamID: String?, progress: Double, seconds: Double,
         persistReceipt: @escaping TVFinalReceiptPersistence = { operation in await operation() }) {
        self.target = target
        self.mediaID = mediaID
        self.season = season
        self.episode = episode
        self.seriesItem = seriesItem
        self.episodeStillPath = episodeStillPath
        self.chosenStreamID = chosenStreamID
        self.progress = progress
        self.seconds = seconds
        self.persistReceipt = persistReceipt
        let prior: (progress: Double, viewing: Int)
        if let season, let episode,
           let receipt = target.episodes?.playbackReceipt(series: mediaID, season: season, episode: episode) {
            prior = (receipt.progress, receipt.viewing)
        } else if season == nil, episode == nil, let record = target.library?.record(mediaID) {
            prior = (record.progress.value, record.viewing ?? 0)
        } else {
            prior = (0, 0)
        }
        expectedViewing = prior.viewing
        desiredViewing = PlaybackReceiptCoverage.viewing(
            prior: prior.viewing, priorProgress: prior.progress, progress: progress
        )
    }

    var canRetry: Bool { terminalOutcome == nil && attemptTask == nil && target.isCurrent }

    func attempt() async -> Outcome {
        if let terminalOutcome { return terminalOutcome }
        if let attemptTask { return await attemptTask.value }
        guard target.isCurrent else { return .authorityLost }
        let task = Task { @MainActor [self] in
            let existing = await durability()
            guard existing == .rejected else { return existing }
            _ = await persistReceipt { [weak self] in
                guard let self, !Task.isCancelled, self.target.isCurrent else { return false }
                return await self.persist()
            }
            guard target.isCurrent else { return .authorityLost }
            return await durability(logsRefusal: true)
        }
        attemptTask = task
        let outcome = await task.value
        attemptTask = nil
        if outcome != .rejected { terminalOutcome = outcome }
        return outcome
    }

    private func persist() async -> Bool {
        guard target.isCurrent else { return false }
        if let season, let episode, let episodes = target.episodes {
            return episodes.record(
                series: mediaID, season: season, episode: episode, fraction: progress,
                seriesItem: seriesItem, episodeStillPath: episodeStillPath, timeSeconds: seconds,
                chosenStreamID: chosenStreamID, playing: false, syncsSoon: true,
                expectedViewing: expectedViewing
            ) && target.isCurrent
        }
        guard season == nil, episode == nil, let library = target.library else { return false }
        return await library.updateProgress(
            mediaID, to: progress, timeSeconds: seconds, playing: false, syncsSoon: true,
            expectedViewing: expectedViewing, whilePresenting: target.lease
        ) && target.isCurrent
    }

    /// `logsRefusal`: the check after a save says why the save did not hold; the one before it only decides
    /// whether a save is needed.
    private func durability(logsRefusal: Bool = false) async -> Outcome {
        guard target.isCurrent else { return .authorityLost }
        let savedProgress: Double?
        let savedSeconds: Double?
        let savedPlaying: Bool?
        let savedViewing: Int?
        let suppressed: Bool
        if let season, let episode {
            let receipt = target.episodes?.playbackReceipt(series: mediaID, season: season, episode: episode)
            savedProgress = receipt?.progress
            savedSeconds = receipt?.seconds
            savedPlaying = receipt?.playing
            savedViewing = receipt?.viewing
            suppressed = receipt?.isSuppressedByReset == true
        } else {
            let record = await target.library?.durableRecord(mediaID)
            savedProgress = record?.progress.value
            savedSeconds = record?.timeSeconds
            savedPlaying = record?.playing
            savedViewing = record.map { $0.viewing ?? 0 }
            suppressed = false
        }
        guard target.isCurrent else { return .authorityLost }
        if let savedViewing, savedViewing > desiredViewing { return .superseded }
        guard !suppressed else {
            if logsRefusal { DenLog.shared.notice(.player, "final progress refused: suppressed by a profile reset") }
            return .rejected
        }
        guard PlaybackReceiptCoverage.covers(
            progress: savedProgress, seconds: savedSeconds, playing: savedPlaying, viewing: savedViewing,
            desiredProgress: progress, desiredSeconds: seconds, desiredViewing: desiredViewing
        ) else {
            guard logsRefusal else { return .rejected }
            DenLog.shared.notice(.player, "final progress not durable: saved progress=\(savedProgress.map { "\($0)" } ?? "none") "
                + "seconds=\(savedSeconds.map { "\($0)" } ?? "none") playing=\(savedPlaying.map { "\($0)" } ?? "none") "
                + "viewing=\(savedViewing.map { "\($0)" } ?? "none"); wanted progress=\(progress) seconds=\(seconds) "
                + "viewing=\(desiredViewing)")
            return .rejected
        }
        return .accepted
    }
}

/// Saving how far the viewer got — split from `PlayerView` so that file stays about the player screen.
extension PlayerView {
    /// Save how far we got on exit so Continue Watching + the progress bars reflect it. Movies go
    /// to the library; episodes go to the per-episode store (the library is series-keyed).
    /// `periodic` is the save made while playing (using the shared cadence): it syncs only while playing
    /// (`PlaybackProgressPersistencePolicy.delivers`). True when a position was saved.
    /// A play/pause change (`explicitPlaying`) and the play's first periodic save (`first`: the state change to
    /// playing comes before a frame, too early to be saved) are what another device's remote shows: they sync now.
    @discardableResult
    func persistProgress(periodic: Bool = false, first: Bool = false,
                         playing explicitPlaying: Bool? = nil, final: Bool = false) -> Bool {
        guard let model, let target = progressTarget else { return false }
        return persistProgress(model: model, target: target, periodic: periodic, first: first,
                               playing: explicitPlaying, final: final)
    }

    /// The production persistence path with its already-admitted player and profile authority made explicit.
    /// Keeping this overload independent of SwiftUI's installed state also makes terminal/nonterminal sequencing
    /// deterministic to exercise: a remote pause can save, playback can advance, then dismissal captures the latter.
    @discardableResult
    func persistProgress(model: PlayerModel, target: PlaybackProgressTarget,
                         periodic: Bool = false, first: Bool = false,
                         playing explicitPlaying: Bool? = nil, final: Bool = false) -> Bool {
        // Episodes record from 8 s so a crash on a just-started episode resumes THAT episode, not the previous
        // one. Movies keep the higher 30 s bar: a movie has no previous-episode fallback problem, and 8 s would
        // drop briefly-sampled movies into Continue Watching (which has no fraction floor, unlike episodes).
        let episodeBar = seasonNumber != nil && episodeNumber != nil
        guard let fraction = Self.persistableFraction(model, content: episodeBar ? .episode : .movie) else { return false }
        noteEpisodeLimit(target.profile, fraction: fraction, playing: periodic && model.state == .playing)
        // Remember which source is playing, so resume returns to it (#1).
        let index = model.currentStreamIndex
        // Identified by opaque Hearth source option or release filename rather than play URL, so resume
        // matches the same source on the next resolve.
        let url = candidates.indices.contains(index) ? candidates[index] : nil
        let chosenStreamID = url.map {
            DeadStreamStore.identity(
                $0, filename: streamMetadata[$0]?.filename,
                sourceOptionID: hearthPlaybackSources[$0]?.sourceOptionID
            )
        }
        // A resume write now carries producer truth. Position equality cannot distinguish a player that just
        // resumed at its saved second from one deliberately paused there; that ambiguity made every remote surface
        // call the former paused until another position arrived.
        let playing = explicitPlaying ?? (periodic && model.state == .playing)
        let delivers = PlaybackProgressPersistencePolicy.delivers(periodic: periodic, playing: playing)
        let syncsNow = explicitPlaying != nil || first
        if mediaID == nil, addonVideo != nil {
            if final {
                finishPlaybackActivity(completed: model.finished || fraction >= 0.9)
            }
            return persistAddonProgress(
                model: model, target: target, fraction: fraction, syncsNow: syncsNow, final: final
            )
        }
        if final, let mediaID {
            finishPlaybackActivity(completed: model.finished || model.creditsReached || fraction >= LibraryRecord.watchedThreshold)
            return persistFinalProgress(
                target: target, mediaID: mediaID, fraction: fraction,
                seconds: model.progress.time, chosenStreamID: chosenStreamID
            )
        }
        if let mediaID, let season = seasonNumber, let episode = episodeNumber {
            guard let episodes = target.episodes else { return false }
            episodes.rememberSourceAffinity(series: mediaID, bingeGroup: playingBingeGroup,
                                            resolution: playingResolution)
            episodes.record(series: mediaID, season: season, episode: episode,
                            fraction: fraction, seriesItem: seriesItem,
                            episodeStillPath: episodeStillPath, timeSeconds: model.progress.time,
                            chosenStreamID: chosenStreamID, playing: playing, syncsSoon: delivers)
            if syncsNow { target.deliverNow() }
            return true
        } else if let mediaID, let library = target.library {
            if let chosenStreamID { MovieReleaseMemory.standard.record(chosenStreamID, for: mediaID) }
            Task {
                await library.updateProgress(mediaID, to: fraction, timeSeconds: model.progress.time,
                                             playing: playing, syncsSoon: delivers)
                if syncsNow { target.deliverNow() }
            }
            return true
        }
        return false
    }

    private func persistAddonProgress(
        model: PlayerModel, target: PlaybackProgressTarget,
        fraction: Double, syncsNow: Bool, final: Bool
    ) -> Bool {
        guard let video = addonVideo, !addonIsLive, target.isCurrent,
              let store = target.profile?.addonState else { return false }
        if final {
            let receipt = AddonPlaybackReceipt(
                video: video, progress: fraction, seconds: model.progress.time,
                completed: model.finished || fraction >= 0.9,
                endedAt: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            store.recordReceipt(receipt)
            target.deliverNow()
        } else {
            store.setProgress(video, fraction: fraction, seconds: model.progress.time)
            if syncsNow { target.deliverNow() }
        }
        return true
    }

    private func persistFinalProgress(target: PlaybackProgressTarget, mediaID: MediaIdentifier,
                                      fraction: Double, seconds: Double, chosenStreamID: String?) -> Bool {
        let receipt = captureFinalProgressReceipt(
            target: target, mediaID: mediaID, fraction: fraction,
            seconds: seconds, chosenStreamID: chosenStreamID
        )
        router.submitFinalProgress(receipt)
        return true
    }

    /// Freeze a terminal position exactly once. Kept separate from submission so the capture rule can be tested
    /// without mounting a SwiftUI environment; ordinary pause/progress saves never call this method.
    func captureFinalProgressReceipt(target: PlaybackProgressTarget, mediaID: MediaIdentifier,
                                     fraction: Double, seconds: Double,
                                     chosenStreamID: String?) -> DismissedPlaybackReceipt {
        if let finalProgressReceipt { return finalProgressReceipt }
        if seasonNumber != nil, episodeNumber != nil {
            target.episodes?.rememberSourceAffinity(series: mediaID, bingeGroup: playingBingeGroup,
                                                    resolution: playingResolution)
        } else if let chosenStreamID {
            MovieReleaseMemory.standard.record(chosenStreamID, for: mediaID)
        }
        let receipt = DismissedPlaybackReceipt(
            target: target, mediaID: mediaID, season: seasonNumber, episode: episodeNumber,
            seriesItem: seriesItem, episodeStillPath: episodeStillPath, chosenStreamID: chosenStreamID,
            progress: fraction, seconds: seconds
        )
        finalProgressReceipt = receipt
        return receipt
    }

    /// What this model's position is worth persisting as. The length is the source's, else the title's runtime:
    /// a session whose source never reported a length saved nothing for its whole run, so a pause and a teardown
    /// resumed at wherever an earlier session had last saved. The position itself is exact either
    /// way; only the fraction is an estimate then.
    static func persistableFraction(_ model: PlayerModel,
                                    content: PlaybackProgressPersistencePolicy.Content) -> Double? {
        let duration = PlaybackProgressPersistencePolicy.duration(
            source: model.progress.duration, expected: model.expectedRuntime
        )
        return PlaybackProgressPersistencePolicy.fraction(
            duration: duration, time: model.progress.time, content: content,
            evidence: .init(
                naturallyFinished: model.finished, creditsReached: model.creditsReached,
                everRenderedAFrame: model.everRenderedAFrame, sourceEverPlayed: model.sourceEverPlayed))
    }
}
