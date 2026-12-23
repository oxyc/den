import DenKit
import DenLibraryClient
import Foundation
import Observation

@MainActor
@Observable
final class MobileDownloadCoordinator {
    enum Phase: Equatable {
        case idle
        case resolving
        case queued
        case preparingSeason(checked: Int, total: Int)
        /// `waiting` is the episodes kept as wanted downloads: not aired yet, or with no source to prepare yet.
        case seasonQueued(queued: Int, existing: Int, unavailable: Int, waiting: Int = 0)
        case unavailable(String)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private var generation: UInt64 = 0
    private var seasonTask: Task<Void, Never>?

    func begin(item: MediaItem, episode: EpisodeCoord?, state: MobileAppState,
               library: LibraryModel, context: MobileContentContext) async {
        invalidate()
        generation &+= 1
        let expected = generation
        guard context.isCurrent(in: state, library: library),
              let session = state.pairedLibrarySession, session.status == .ready,
              session.library === library else {
            phase = .unavailable("Downloads require a freshly synced household profile.")
            return
        }
        phase = .resolving
        let durable = await session.startDurableDownload(item, episode: episode, from: library)
        guard generation == expected, context.isCurrent(in: state, library: library) else { return }
        switch durable {
        case .queued, .changed:
            phase = .queued
        case .updateRequired:
            phase = .unavailable("Update Required")
        case .unavailable:
            phase = .failed("Downloads couldn’t be reached. Try again.")
        }
    }

    // swiftlint:disable:next function_parameter_count
    func beginSeason(item: MediaItem, season: Int, coordinates: [EpisodeCoord],
                     watched: Set<EpisodeCoord>, episodes: [Episode] = [], state: MobileAppState,
                     library: LibraryModel, context: MobileContentContext,
                     locale: Locale = Locale(identifier: "en")) async {
        invalidate()
        generation &+= 1
        let expected = generation
        let task = Task {
            await runSeason(
                item: item, season: season, coordinates: coordinates,
                state: state, library: library, context: context, locale: locale, generation: expected
            )
        }
        seasonTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        if generation == expected { seasonTask = nil }
    }

    // swiftlint:disable:next function_parameter_count
    private func runSeason(item: MediaItem, season: Int, coordinates: [EpisodeCoord],
                           state: MobileAppState, library: LibraryModel, context: MobileContentContext,
                           locale: Locale, generation expected: UInt64) async {
        guard generation == expected, !Task.isCancelled else { return }
        guard season > 0, context.isCurrent(in: state, library: library),
              let session = state.pairedLibrarySession, session.status == .ready,
              session.library === library,
              library.presentationLease(for: item.identifier) != nil else {
            if generation == expected, !Task.isCancelled {
                phase = .unavailable("Season downloads require a freshly synced household profile.")
            }
            return
        }
        phase = .preparingSeason(checked: 0, total: max(coordinates.count, 1))
        switch await session.startDurableSeason(item, season: season, from: library, locale: locale) {
        case .queued, .changed:
            guard generation == expected, context.isCurrent(in: state, library: library) else { return }
            let seasonJobs = session.jobDownloads.filter {
                $0.requestKind == "season" && $0.content.mediaIdentifier == item.identifier && $0.season == season
            }
            phase = .seasonQueued(
                queued: seasonJobs.filter { $0.state == .queued || $0.state == .active }.count,
                existing: seasonJobs.filter { $0.state == .completed }.count,
                unavailable: seasonJobs.filter { $0.state == .failed }.count,
                waiting: seasonJobs.filter { $0.state == .wanted }.count
            )
        case .updateRequired:
            phase = .unavailable("Update Required")
        case .unavailable:
            phase = .failed("Downloads couldn’t be reached. Try again.")
        }
    }

    func invalidate() {
        generation &+= 1
        seasonTask?.cancel()
        seasonTask = nil
        phase = .idle
    }
}
