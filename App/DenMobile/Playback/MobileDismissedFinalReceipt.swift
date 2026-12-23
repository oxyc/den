import DenKit
import DenLibraryClient
import Foundation

/// The smallest state needed to retry a rejected final position after its player presentation is gone. It owns no
/// backend, AVPlayer, audio lease, stream candidate, subtitle inventory or continuation, and every store hop is
/// fenced by the exact viewer/library authority that captured the receipt.
@MainActor
final class MobileDismissedFinalReceipt {
    enum Outcome: Equatable { case accepted, rejected, superseded, authorityLost }

    let message = "Your progress couldn’t be saved. Try again before continuing."
    private let state: MobileAppState
    private let library: LibraryModel
    private let context: MobileContentContext
    private let presentation: LibraryModel.PresentationLease?
    private let session: PairedLibrarySession?
    private let metadataAuthorityRevision: Int?
    private let item: MediaItem
    private let episode: EpisodeCoord?
    private let progress: Double
    private let seconds: Double
    private let expectedViewing: Int
    private let persistReceipt: MobileFinalReceiptPersistence
    private var retryTask: Task<Outcome, Never>?

    init(state: MobileAppState, library: LibraryModel, context: MobileContentContext,
         presentation: LibraryModel.PresentationLease?, session: PairedLibrarySession?,
         metadataAuthorityRevision: Int?, item: MediaItem, episode: EpisodeCoord?,
         progress: Double, seconds: Double, expectedViewing: Int,
         persistReceipt: @escaping MobileFinalReceiptPersistence) {
        self.state = state
        self.library = library
        self.context = context
        self.presentation = presentation
        self.session = session
        self.metadataAuthorityRevision = metadataAuthorityRevision
        self.item = item
        self.episode = episode
        self.progress = progress
        self.seconds = seconds
        self.expectedViewing = expectedViewing
        self.persistReceipt = persistReceipt
    }

    var canRetry: Bool { retryTask == nil && authorityIsCurrent }

    func retry() async -> Outcome {
        if let retryTask { return await retryTask.value }
        guard authorityIsCurrent else { return .authorityLost }
        let task = Task { @MainActor [self] in
            let existing = await durability()
            guard existing == .rejected else { return existing }
            _ = await persistReceipt { [weak self] in
                guard let self, !Task.isCancelled, self.authorityIsCurrent else { return false }
                return await self.persist()
            }
            guard authorityIsCurrent else { return .authorityLost }
            return await durability()
        }
        retryTask = task
        let outcome = await task.value
        retryTask = nil
        return outcome
    }

    private var authorityIsCurrent: Bool {
        guard context.isCurrent(in: state, library: library),
              presentation.map(library.permitsPresentation) ?? true else { return false }
        if let session, let metadataAuthorityRevision {
            return state.pairedLibrarySession === session && session.library === library
                && PlaybackSession.retainsAuthority(
                    expectedRevision: metadataAuthorityRevision,
                    currentRevision: session.metadataAuthorityRevision
                )
        }
        return state.localLibrary === library && state.library === library
    }

    private func persist() async -> Bool {
        guard authorityIsCurrent else { return false }
        if let episode {
            if let session, session.library === library, let projection = session.episodes {
                return await session.recordEpisodePlayback(
                    series: item, coord: episode, progress: progress, seconds: seconds,
                    playing: false, expectedViewing: expectedViewing, schedulesImmediately: true,
                    in: projection, from: library, whilePresenting: presentation
                )
            }
            guard state.localLibrary === library, let projection = state.localEpisodes else { return false }
            do {
                let accepted = try await projection.record(
                    series: item, season: episode.season, episode: episode.episode,
                    progress: progress, seconds: seconds, playing: false,
                    expectedViewing: expectedViewing
                )
                await state.publishLocalEpisodeChanges(from: projection)
                return accepted && authorityIsCurrent
            } catch { return false }
        }
        return await library.updateProgress(
            item.identifier, to: progress, timeSeconds: seconds, playing: false, syncsSoon: true,
            expectedViewing: expectedViewing, whilePresenting: presentation
        ) && authorityIsCurrent
    }

    private func durability() async -> Outcome {
        guard authorityIsCurrent else { return .authorityLost }
        let savedProgress: Double?
        let savedSeconds: Double?
        let savedPlaying: Bool?
        let savedViewing: Int?
        let isSuppressedByReset: Bool
        if let episode {
            let projection = session?.library === library ? session?.episodes
                : (state.localLibrary === library ? state.localEpisodes : nil)
            let receipt = await projection?.playbackReceipt(for: item.identifier, coord: episode)
            savedProgress = receipt?.progress
            savedSeconds = receipt?.seconds
            savedPlaying = receipt?.playing
            savedViewing = receipt?.viewing
            isSuppressedByReset = receipt?.isSuppressedByReset == true
        } else {
            let record = await library.durableRecord(item.identifier)
            savedProgress = record?.progress.value
            savedSeconds = record?.timeSeconds
            savedPlaying = record?.playing
            savedViewing = record.map { $0.viewing ?? 0 }
            isSuppressedByReset = false
        }
        guard authorityIsCurrent else { return .authorityLost }
        if let savedViewing, savedViewing > expectedViewing { return .superseded }
        guard !isSuppressedByReset else { return .rejected }
        return PlaybackReceiptCoverage.covers(
            progress: savedProgress, seconds: savedSeconds, playing: savedPlaying, viewing: savedViewing,
            desiredProgress: progress, desiredSeconds: seconds, desiredViewing: expectedViewing
        ) ? .accepted : .rejected
    }
}
