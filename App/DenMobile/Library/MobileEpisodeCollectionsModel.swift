import DenKit
import DenLibraryClient
import Foundation
import Observation
// The full and incremental projections share one publication fence, so they stay in one file.
// swiftlint:disable file_length

/// Scene-local loading and policy-aware hydration around the shared episode collection composer.
@MainActor
@Observable
final class MobileEpisodeCollectionsModel {
    private(set) var collections: EpisodeLibraryCollections?
    /// Exposed internally so the focused performance tests can prove a stable revision is not projected twice.
    private(set) var projectionLoadCount = 0
    /// Exact title authority that produced the last successful repair. Approval-only edits leave unrelated entries
    /// intact, while revoke/restore changes that title's epoch and makes it eligible for one fresh hydration.
    private var attemptedHydrations: [MediaIdentifier: String] = [:]
    private struct HydrationCandidate: Sendable {
        let id: MediaIdentifier
        let presentationAuthority: String
    }
    private struct HydrationAttempt {
        let token: UUID
        let task: Task<Bool, Never>
    }
    private var hydrationAttempts: [MediaIdentifier: HydrationAttempt] = [:]
    private var namespace: String?
    private var authorityRevision: Int?
    private var projectedConfigurationKey: String?
    private var projectedSemanticKey: String?
    private var projectedStore: ObjectIdentifier?
    private var projectedSeriesRevisions: [MediaIdentifier: Int] = [:]
    /// The title records the current projection was built from, so a library publication reprojects only the titles
    /// whose record changed. A series' Continue entry reads its own record alone (`continueEntry(for:library:)`).
    private var projectedTitleRecords: [MediaIdentifier: LibraryRecord] = [:]
    /// The Continue Watching candidates the current row was assembled from (those it can place), so a write asks again
    /// about the series it changed and the row is assembled from the rest as they were.
    private var projectedContinueCandidates: [EpisodeContinueCandidate] = []
    /// Numbers each refresh as it starts. Only the newest may publish: an older one that finished late was built from
    /// older inputs, and accepting it would show (and checkpoint) a row that a later write already replaced.
    private var projectionSequence = 0
    private(set) var publicationRevision = 0
    private(set) var incrementalProjectionCount = 0
    private(set) var incrementallyProjectedSeriesCount = 0

#if DEBUG
    var beforeProjectionPublication: (() async -> Void)?
    var beforeMetadataHydration: (() async -> Void)?
#endif

    private struct IncrementalPreparation: Sendable {
        let candidates: [EpisodeContinueCandidate]
        let row: EpisodeContinueRow
        let history: [EpisodeHistoryEntry]
        let sizes: [MediaIdentifier: PosterSeriesSize]
        let sizeRefreshIDs: [MediaIdentifier]
    }

    private struct ProjectionCandidate: Sendable {
        let collections: EpisodeLibraryCollections
        let continueCandidates: [EpisodeContinueCandidate]
        let store: ObjectIdentifier
        let seriesRevisions: [MediaIdentifier: Int]
        let titleRecords: [MediaIdentifier: LibraryRecord]
        let incrementalSeriesCount: Int
    }

    private struct IncrementalRequest {
        let current: EpisodeLibraryCollections
        let continueCandidates: [EpisodeContinueCandidate]
        let store: ObjectIdentifier
        let revisions: [MediaIdentifier: Int]
        /// The titles whose library record differs from the one the current projection was built from.
        let changedTitles: Set<MediaIdentifier>
        let titleRecords: [MediaIdentifier: LibraryRecord]
        let library: LibraryModel
        let episodes: EpisodeLibraryModel
    }

    func reset() {
        projectedConfigurationKey = nil
        projectedSemanticKey = nil
        projectedStore = nil
        projectedSeriesRevisions = [:]
        projectedTitleRecords = [:]
        projectedContinueCandidates = []
        projectionSequence &+= 1
        for attempt in hydrationAttempts.values { attempt.task.cancel() }
        hydrationAttempts.removeAll()
        publish(nil, marks: nil)
    }

    func configurationKey(state: MobileAppState, library: LibraryModel) -> String {
        let projection = projectionConfigurationKey(state: state, library: library)
        guard !state.isContinuingLocally,
              let session = state.pairedLibrarySession, session.library === library,
              session.episodes != nil else { return projection }
        // An approval restoration can make an episode-only series hydratable without changing either the title
        // collections or the episode store. Keep that narrow retry signal in SwiftUI's request identity while the
        // projection identity below remains stable, so Library performs the repair without rebuilding its rows.
        return "\(projection):policy=\(library.presentationPolicyRevision):"
            + "restore=\(library.presentationRestoreRevision)"
    }

    private func projectionConfigurationKey(state: MobileAppState, library: LibraryModel) -> String {
        let projection = "\(Self.projectionRevision(library)):\(state.airingRevision)"
        if state.isContinuingLocally, state.localLibrary === library, state.localEpisodes != nil {
            return "\(MobileContentContext(state: state, library: library).authority):"
                + "\(state.localEpisodeRevision):\(projection)"
        }
        guard let session = state.pairedLibrarySession, session.library === library,
              session.episodes != nil else { return "none:\(projection)" }
        return "\(MobileContentContext(state: state, library: library).authority):"
            + "\(session.episodeRevision):\(projection)"
    }

    /// SwiftUI task identity must be O(1). The old implementation hashed every rendered field of every library
    /// record from several `body` getters. Semantic equality is still checked off-main inside `refresh`.
    static func projectionRevision(_ library: LibraryModel) -> Int {
        library.contentRevision
    }

    nonisolated private static func semanticProjectionRevision(_ records: [[LibraryRecord]]) -> Int? {
        var hasher = Hasher()
        for collection in records {
            guard !Task.isCancelled else { return nil }
            hasher.combine(collection.count)
            for record in collection {
                hasher.combine(record.id)
                hasher.combine(record.status.value)
                hasher.combine(record.status.at)
                hasher.combine(record.progress.value)
                hasher.combine(record.progress.at)
                hasher.combine(record.timeSeconds)
                hasher.combine(record.playing)
                hasher.combine(record.addedAt)
                hasher.combine(record.watchedAt)
                hasher.combine(record.title)
                hasher.combine(record.posterPath)
                hasher.combine(record.year)
                hasher.combine(record.genreIDs)
                hasher.combine(record.voteAverage)
            }
        }
        return hasher.finalize()
    }

    // Local projection selection and paired policy-aware hydration share one publication fence.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func refresh(state: MobileAppState, library: LibraryModel, context: MobileContentContext) async {
        projectionSequence &+= 1
        let sequence = projectionSequence
        let configurationKey = projectionConfigurationKey(state: state, library: library)
        var needsProjection = projectedConfigurationKey != configurationKey || collections == nil
        var pendingSemanticKey: String?
        let span = Perf.begin("mobile episode projection")
        defer {
            Perf.end(
                span,
                "full \(projectionLoadCount) incremental \(incrementalProjectionCount) "
                    + "series \(incrementallyProjectedSeriesCount)"
            )
        }
        guard context.isCurrent(in: state, library: library) else {
            publish(nil, marks: state.seriesMarks)
            return
        }
        if needsProjection {
            let records = [library.watchlist, library.continueWatching, library.watched]
            let revisionTask = Task.detached(priority: .userInitiated) {
                Self.semanticProjectionRevision(records)
            }
            let semanticRevision = await withTaskCancellationHandler {
                await revisionTask.value
            } onCancel: {
                revisionTask.cancel()
            }
            guard let semanticRevision, !Task.isCancelled,
                  context.isCurrent(in: state, library: library) else { return }
            let episodeRevision: Int
            if state.isContinuingLocally, state.localLibrary === library {
                episodeRevision = state.localEpisodeRevision
            } else {
                episodeRevision = state.pairedLibrarySession?.episodeRevision ?? -1
            }
            let semanticKey = "\(context.authority):\(episodeRevision):\(semanticRevision):\(state.airingRevision)"
            if projectedSemanticKey == semanticKey, collections != nil {
                projectedConfigurationKey = configurationKey
                // Paired metadata can become newly authorized while every immutable row remains identical. Keep the
                // existing projection, but continue into missing-metadata repair. Local mode has no such repair.
                if state.isContinuingLocally, state.localLibrary === library { return }
                needsProjection = false
            } else {
                pendingSemanticKey = semanticKey
            }
        }
        if state.isContinuingLocally, state.localLibrary === library,
           let episodes = state.localEpisodes {
            guard needsProjection else { return }
            guard !Task.isCancelled,
                  let candidate = await loadOrUpdate(library: library, episodes: episodes) else { return }
#if DEBUG
            await beforeProjectionPublication?()
#endif
            guard context.isCurrent(in: state, library: library), state.localEpisodes === episodes,
                  !Task.isCancelled, sequence == projectionSequence else { return }
            accept(candidate, marks: state.seriesMarks)
            projectedConfigurationKey = configurationKey
            projectedSemanticKey = pendingSemanticKey
            return
        }
        guard let session = state.pairedLibrarySession, session.library === library,
              let episodes = session.episodes else {
            publish(nil, marks: state.seriesMarks)
            return
        }
        // Match tvOS: publish the local projection immediately. Metadata repair is useful, but it must never
        // hold an already-readable Continue Watching row behind several round trips.
        if needsProjection {
            guard !Task.isCancelled,
                  let candidate = await loadOrUpdate(library: library, episodes: episodes) else { return }
#if DEBUG
            await beforeProjectionPublication?()
#endif
            guard isCurrent(context, state: state, library: library, session: session, episodes: episodes),
                  sequence == projectionSequence else {
                return
            }
            accept(candidate, marks: state.seriesMarks)
            projectedConfigurationKey = configurationKey
            projectedSemanticKey = pendingSemanticKey
        }

        guard !Task.isCancelled else { return }
        let missing = await episodes.missingMetadataSeries()
        guard isCurrent(context, state: state, library: library, session: session, episodes: episodes) else { return }
        if namespace != session.namespaceID || authorityRevision != session.metadataAuthorityRevision {
            replaceHydrationAuthority(
                namespace: session.namespaceID, authorityRevision: session.metadataAuthorityRevision
            )
        }
        let hydrationNamespace = session.namespaceID
        let hydrationAuthorityRevision = session.metadataAuthorityRevision
        let pending = hydrationCandidates(in: Set(missing), library: library)
        guard !pending.isEmpty else { return }
        let beforeHydrationRevision = await episodes.contentRevision
        guard isCurrent(context, state: state, library: library, session: session, episodes: episodes) else { return }
        var completed: [HydrationCandidate] = []
        await withTaskGroup(of: (HydrationCandidate, Bool).self) { group in
            for candidate in pending {
                group.addTask {
                    (candidate, await self.hydrateMetadata(candidate.id) {
                        await session.hydrateEpisodeMetadata(
                            candidate.id, in: episodes, from: library, notify: false
                        )
                    })
                }
            }
            for await (candidate, hydrated) in group where hydrated {
                completed.append(candidate)
            }
        }
        guard isCurrent(context, state: state, library: library, session: session, episodes: episodes),
              namespace == hydrationNamespace, authorityRevision == hydrationAuthorityRevision,
              session.namespaceID == hydrationNamespace,
              session.metadataAuthorityRevision == hydrationAuthorityRevision else { return }
        markHydrated(completed, library: library)
        // Publish at most one `episodeRevision` bump for the whole batch so Continue Watching re-projects once
        // instead of reshuffling and cancelling sibling tasks after each individual series finishes.
        await session.publishEpisodeRevisionIfChanged(
            from: beforeHydrationRevision, in: episodes, from: library
        )
    }

    private func load(
        library: LibraryModel, episodes: EpisodeLibraryModel
    ) async -> (collections: EpisodeLibraryCollections, candidates: [EpisodeContinueCandidate]) {
        projectionLoadCount &+= 1
        let watchlist = library.watchlist
        let continued = library.continueWatching
        let watched = library.watched
        return await EpisodeLibraryCollections.loaded(
            titleWatchlist: watchlist, titleContinueWatching: continued,
            titleWatched: watched, episodes: episodes
        )
    }

    /// A replacement refresh joins an older attempt. If inactivity canceled that shared work, the active waiter
    /// retries after it drains instead of treating the still-in-flight ID as completed and losing it indefinitely.
    private func hydrateMetadata(
        _ id: MediaIdentifier, operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        for _ in 0..<2 {
            guard !Task.isCancelled else { return false }
            let attempt: HydrationAttempt
            let joinedExisting: Bool
            if let existing = hydrationAttempts[id] {
                attempt = existing
                joinedExisting = true
            } else {
                let token = UUID()
                let task = Task { @MainActor [weak self] in
#if DEBUG
                    await self?.beforeMetadataHydration?()
#endif
                    guard !Task.isCancelled else { return false }
                    let hydrated = await operation()
                    return hydrated && !Task.isCancelled
                }
                attempt = HydrationAttempt(token: token, task: task)
                hydrationAttempts[id] = attempt
                joinedExisting = false
            }
            let hydrated = await withTaskCancellationHandler {
                await attempt.task.value
            } onCancel: {
                attempt.task.cancel()
            }
            if hydrationAttempts[id]?.token == attempt.token {
                hydrationAttempts.removeValue(forKey: id)
            }
            guard !Task.isCancelled else { return false }
            if hydrated { return true }
            guard joinedExisting, attempt.task.isCancelled else { return false }
        }
        return false
    }

    private func replaceHydrationAuthority(namespace: String, authorityRevision: Int) {
        self.namespace = namespace
        self.authorityRevision = authorityRevision
        attemptedHydrations.removeAll()
        for attempt in hydrationAttempts.values { attempt.task.cancel() }
        hydrationAttempts.removeAll()
    }

    private func hydrationCandidates(
        in missing: Set<MediaIdentifier>, library: LibraryModel
    ) -> [HydrationCandidate] {
        Array(missing.lazy.compactMap { id in
            let authority = library.presentationAuthorityRevision(for: id)
            return self.attemptedHydrations[id] == authority
                ? nil : HydrationCandidate(id: id, presentationAuthority: authority)
        }.prefix(6))
    }

    private func markHydrated(_ completed: [HydrationCandidate], library: LibraryModel) {
        for candidate in completed where
            library.presentationAuthorityRevision(for: candidate.id) == candidate.presentationAuthority {
            attemptedHydrations[candidate.id] = candidate.presentationAuthority
        }
    }

#if DEBUG
    func hydrateMetadataForTesting(
        _ id: MediaIdentifier, operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        await hydrateMetadata(id, operation: operation)
    }

    func replaceHydrationAuthorityForTesting(namespace: String, authorityRevision: Int) {
        replaceHydrationAuthority(namespace: namespace, authorityRevision: authorityRevision)
    }

    func hydrationCandidatesForTesting(
        _ ids: Set<MediaIdentifier>, library: LibraryModel
    ) -> [MediaIdentifier] {
        hydrationCandidates(in: ids, library: library).map(\.id)
    }

    func markHydratedForTesting(_ ids: Set<MediaIdentifier>, library: LibraryModel) {
        let candidates = ids.map {
            HydrationCandidate(
                id: $0, presentationAuthority: library.presentationAuthorityRevision(for: $0)
            )
        }
        markHydrated(candidates, library: library)
    }
#endif
}

extension MobileEpisodeCollectionsModel {
    private func loadOrUpdate(
        library: LibraryModel, episodes: EpisodeLibraryModel
    ) async -> ProjectionCandidate? {
        guard !Task.isCancelled else { return nil }
        let store = ObjectIdentifier(episodes)
        let revisions = await episodes.collectionSeriesRevisions()
        guard !Task.isCancelled else { return nil }
        let lists = [library.watchlist, library.continueWatching, library.watched]
        let previous = projectedStore == store ? projectedTitleRecords : [:]
        let titleTask = Task.detached(priority: .userInitiated) { Self.titleRecords(lists, against: previous) }
        let titles = await withTaskCancellationHandler {
            await titleTask.value
        } onCancel: {
            titleTask.cancel()
        }
        guard let titles, !Task.isCancelled else { return nil }
        guard let current = collections, projectedStore == store else {
            let loaded = await load(library: library, episodes: episodes)
            guard !Task.isCancelled else { return nil }
            return ProjectionCandidate(
                collections: loaded.collections, continueCandidates: loaded.candidates, store: store,
                seriesRevisions: revisions, titleRecords: titles.records, incrementalSeriesCount: 0
            )
        }

        // A library publication (display hydration, a sync's records) reprojects only the titles it changed, as an
        // episode write reprojects only its series: the full aggregate re-asked den-core about every started series.
        return await updateIncrementally(IncrementalRequest(
            current: current, continueCandidates: projectedContinueCandidates, store: store, revisions: revisions,
            changedTitles: titles.changed, titleRecords: titles.records, library: library, episodes: episodes
        ))
    }

    /// The title records by id (a later list wins, as `EpisodeLibraryCollections.load` merges them), and the ids
    /// whose record differs from `previous`.
    nonisolated private static func titleRecords(
        _ lists: [[LibraryRecord]], against previous: [MediaIdentifier: LibraryRecord]
    ) -> (records: [MediaIdentifier: LibraryRecord], changed: Set<MediaIdentifier>)? {
        var records: [MediaIdentifier: LibraryRecord] = [:]
        for list in lists {
            guard !Task.isCancelled else { return nil }
            for record in list { records[record.id] = record }
        }
        var changed = Set<MediaIdentifier>()
        for (id, record) in records where previous[id] != record { changed.insert(id) }
        for id in previous.keys where records[id] == nil { changed.insert(id) }
        return (records, changed)
    }

    private func updateIncrementally(_ request: IncrementalRequest) async -> ProjectionCandidate? {
        let changed = Set(request.revisions.keys).union(projectedSeriesRevisions.keys).filter {
            request.revisions[$0] != projectedSeriesRevisions[$0]
        }.union(request.changedTitles)
        guard !changed.isEmpty else {
            return ProjectionCandidate(
                collections: request.current, continueCandidates: request.continueCandidates, store: request.store,
                seriesRevisions: request.revisions, titleRecords: request.titleRecords, incrementalSeriesCount: 0
            )
        }

        let titleRecords = request.library.watchlist
            + request.library.continueWatching + request.library.watched
        guard let replacements = await continuationReplacements(
            changed, episodes: request.episodes, titleRecords: titleRecords
        ) else { return nil }
        // History's WatchedIndex reprojects only stale series. Reading its sorted result is much cheaper than the
        // former full aggregate load, while preserving title-level history merging exactly.
        let nextHistory = await request.episodes.history(library: titleRecords)
        let dismissals = await request.episodes.titleDismissals()
        guard !Task.isCancelled else { return nil }
        let titleContinue = request.library.continueWatching
        let preparationTask = Task.detached(priority: .userInitiated) {
            Self.prepareIncremental(
                current: request.current, kept: request.continueCandidates, changed: changed,
                titleRecords: titleRecords, replacements: replacements, history: nextHistory,
                titleContinue: titleContinue, dismissals: dismissals
            )
        }
        let preparation = await withTaskCancellationHandler {
            await preparationTask.value
        } onCancel: {
            preparationTask.cancel()
        }
        guard let preparation, !Task.isCancelled else { return nil }
        return await assembleIncremental(
            request, changed: changed, preparation: preparation
        )
    }

    private func continuationReplacements(
        _ changed: Set<MediaIdentifier>, episodes: EpisodeLibraryModel,
        titleRecords: [LibraryRecord]
    ) async -> [EpisodeContinueCandidate]? {
        let replacements = await episodes.continueCandidates(for: changed, library: titleRecords)
        return Task.isCancelled ? nil : replacements
    }

    private func assembleIncremental(
        _ request: IncrementalRequest, changed: Set<MediaIdentifier>,
        preparation: IncrementalPreparation
    ) async -> ProjectionCandidate? {
        let freshSizes = await request.episodes.posterSeriesSizes(for: preparation.sizeRefreshIDs)
        guard !Task.isCancelled else { return nil }
        let freshMarks = await request.episodes.markedSeries(among: Array(changed))
        guard !Task.isCancelled else { return nil }
        let marked = request.current.markedSeries.subtracting(changed).union(freshMarks)
        let titleWatched = request.library.watched
        let assemblyTask = Task.detached(priority: .userInitiated) { () -> EpisodeLibraryCollections? in
            guard !Task.isCancelled else { return nil }
            var sizes = preparation.sizes
            sizes.merge(freshSizes) { _, fresh in fresh }
            return EpisodeLibraryCollections(
                continueRow: preparation.row, titleWatched: titleWatched, episodeHistory: preparation.history,
                posterSeriesSizes: sizes, markedSeries: marked
            )
        }
        let collections = await withTaskCancellationHandler {
            await assemblyTask.value
        } onCancel: {
            assemblyTask.cancel()
        }
        guard let collections, !Task.isCancelled else { return nil }
        return ProjectionCandidate(
            collections: collections, continueCandidates: preparation.candidates, store: request.store,
            seriesRevisions: request.revisions, titleRecords: request.titleRecords,
            incrementalSeriesCount: changed.count
        )
    }

    // swiftlint:disable:next function_parameter_count
    nonisolated private static func prepareIncremental(
        current: EpisodeLibraryCollections, kept: [EpisodeContinueCandidate], changed: Set<MediaIdentifier>,
        titleRecords: [LibraryRecord], replacements: [EpisodeContinueCandidate],
        history: [EpisodeHistoryEntry], titleContinue: [LibraryRecord], dismissals: [MediaIdentifier: Date]
    ) -> IncrementalPreparation? {
        guard !Task.isCancelled else { return nil }
        // Only the candidates the row can place are kept: the rest add nothing to it.
        let candidates = kept.filter { !changed.contains($0.id) } + replacements.filter(\.row.mayBeOnRow)
        let row = EpisodeContinueRow.assemble(candidates, titleContinueWatching: titleContinue,
                                              titleDismissals: dismissals)
        let sizeIDs = Set(titleRecords.map(\.id)).union(row.entries.map(\.id)).union(history.map(\.id))
        guard !Task.isCancelled else { return nil }
        var sizes = current.posterSeriesSizes.filter { sizeIDs.contains($0.key) }
        let refresh = changed.intersection(sizeIDs).union(sizeIDs.subtracting(sizes.keys))
        for id in refresh { sizes[id] = nil }
        return IncrementalPreparation(
            candidates: candidates, row: row, history: history, sizes: sizes, sizeRefreshIDs: Array(refresh)
        )
    }

    /// `marks` is where posters read which series have an episode mark; it follows every publication.
    private func publish(_ loaded: EpisodeLibraryCollections?, marks: MobileSeriesMarks?) {
        marks?.replace(loaded?.markedSeries ?? [])
        guard loaded != collections else { return }
        collections = loaded
        publicationRevision &+= 1
    }

    private func accept(_ candidate: ProjectionCandidate, marks: MobileSeriesMarks?) {
        projectedStore = candidate.store
        projectedSeriesRevisions = candidate.seriesRevisions
        projectedTitleRecords = candidate.titleRecords
        projectedContinueCandidates = candidate.continueCandidates
        if candidate.incrementalSeriesCount > 0 {
            incrementalProjectionCount &+= 1
            incrementallyProjectedSeriesCount &+= candidate.incrementalSeriesCount
        }
        publish(candidate.collections, marks: marks)
    }

    private func isCurrent(
        _ context: MobileContentContext, state: MobileAppState, library: LibraryModel,
        session: PairedLibrarySession, episodes: EpisodeLibraryModel
    ) -> Bool {
        context.isCurrent(in: state, library: library) && session.episodes === episodes && !Task.isCancelled
    }
}
