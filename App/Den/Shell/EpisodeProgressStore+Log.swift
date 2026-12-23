import DenKit
import DenLibraryClient
import Foundation

// MARK: - The record log (Den Web P2)

extension EpisodeProgressStore {
    /// Merge what the record log holds into the shared store, then rebuild the series it changed. True when anything
    /// changed. The rule is the shared store's (`EpisodeLibraryModel.merge`), the iPhone's own.
    func mergeFromLog(episodes: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) -> Bool {
        guard model.assumeIsolated({ $0.fold(episodes: episodes, extras: extras) }) else { return false }
        refreshChanged()
        nameWhatArrivedNameless()
        return true
    }

    /// Whatever arrived without display gets a name, or it stays in the store invisible: the wire carries no
    /// text, so every row from another device (or restored after a reinstall) lands here nameless. Detached
    /// because a merge must not wait on TMDB — the progress is already saved by this point.
    func nameWhatArrivedNameless() {
        guard resolveDisplay != nil else { return }
        Task { [weak self] in await self?.hydrateMissingContinueDisplay() }
    }
}

/// Hands the record log the TV's episode progress: the shared store itself, reached once it is open. A merge goes
/// through `EpisodeProgressStore.mergeFromLog`, so the screens' read view follows it.
struct EpisodeProgressLogBridge: EpisodeProgressSyncing {
    let store: EpisodeProgressStore

    func trackerEvents() async throws -> [TrackerEvent] {
        await store.ready()
        guard await store.journalError == nil else { throw LibraryStoreError() }
        return try await store.model.trackerEvents()
    }

    func episodeStates() async -> [EpisodeState] {
        await store.ready()
        return await store.model.episodeStates()
    }
    func revision() async -> Int? {
        await store.ready()
        return await store.model.revision()
    }
    func durableRevision() async -> Int? {
        await store.ready()
        return await store.model.durableRevision()
    }
    func titleExtras() async -> [MediaIdentifier: TitleExtras] {
        await store.ready()
        return await store.model.titleExtras()
    }
    func merge(episodes: [EpisodeState], extras: [MediaIdentifier: TitleExtras]) async -> Bool {
        await store.ready()
        return await store.mergeFromLog(episodes: episodes, extras: extras)
    }
}
