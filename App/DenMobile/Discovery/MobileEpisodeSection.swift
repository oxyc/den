import DenKit
import DenLibraryClient
import Foundation
import Nuke
import Observation
import SwiftUI

/// One capability for every episode action that can ask addons, start playback, send to a TV, or enqueue a
/// download. Unknown episode metadata remains usable; a known far-future episode does no external work.
enum MobileEpisodeSourceActionPolicy {
    static func runtimeMinutes(for coord: EpisodeCoord?, in episodes: [Episode], fallback: Int?) -> Int? {
        let exact = coord.flatMap { coord in
            episodes.first {
                $0.seasonNumber == coord.season && $0.episodeNumber == coord.episode
            }?.runtime
        }
        return [exact, fallback].compactMap { $0 }.first(where: { $0 > 0 })
    }

    static func blockedCoordinates(
        in episodes: [Episode], now: Date = Date(), timeZone: TimeZone = .current
    ) -> Set<EpisodeCoord> {
        Set(episodes.compactMap { episode in
            guard !episode.airWindow(now: now, timeZone: timeZone).resolves else { return nil }
            return EpisodeCoord(season: episode.seasonNumber, episode: episode.episodeNumber)
        })
    }

    static func allows(
        _ coord: EpisodeCoord, in episodes: [Episode], now: Date = Date(), timeZone: TimeZone = .current
    ) -> Bool {
        episodes.first {
            $0.seasonNumber == coord.season && $0.episodeNumber == coord.episode
        }?.airWindow(now: now, timeZone: timeZone).resolves ?? true
    }

    /// Recheck at the callback boundary: a retained menu/swipe action can outlive the presentation that built it.
    @discardableResult
    static func perform(
        _ coord: EpisodeCoord, in episodes: [Episode],
        now: Date = Date(), timeZone: TimeZone = .current,
        whileCurrent: () -> Bool = { true }, action: () -> Void
    ) -> Bool {
        guard whileCurrent(), allows(coord, in: episodes, now: now, timeZone: timeZone) else { return false }
        action()
        return true
    }
}

// Episode presentation and its paired/local authority fences are intentionally kept beside both selector views.
// swiftlint:disable file_length

@MainActor
@Observable
final class MobileEpisodePresentation {
    nonisolated static let metadataFailureMessageKey =
        "Couldn’t load episode names. Synced progress is still available."

    private(set) var selections: [EpisodeLibraryModel.EpisodeSelection] = []
    private(set) var episodes: [Episode] = []
    private(set) var seriesState: SeriesWatchState?
    private(set) var error: String?
    private(set) var isBusy = false
    private(set) var isLoadingMetadata = false
    private(set) var metadataRetryRequest = 0
    var selectedSeason: Int?
    @ObservationIgnored private var seriesGate = MobileSeriesRevisionGate()
    @ObservationIgnored private(set) var configurationLoadCount = 0
    @ObservationIgnored private var handledMetadataRetryRequest = 0
    @ObservationIgnored private var metadataLoadID: UUID?

#if DEBUG
    var beforeProjectionCommit: (() async -> Void)?
#endif

    private struct ProjectionCommit {
        let state: MobileAppState
        let library: LibraryModel
        let context: MobileContentContext
        let projection: EpisodeLibraryModel
        let detail: MediaDetail
        let season: Int?
        let detailRevision: Int
    }

    // Authority checks deliberately remain adjacent to each suspension point.
    // swiftlint:disable:next function_parameter_count
    func configure(state: MobileAppState, library: LibraryModel, detail: MediaDetail,
                   context: MobileContentContext, allowsDiscovery: Bool,
                   heldSelection: EpisodeCoord?, reloading: Bool = false,
                   allowsPublication: @escaping @MainActor () -> Bool = { true },
                   onTargetResolved: (@MainActor (EpisodeCoord?) -> Void)? = nil) async -> EpisodeCoord? {
        guard allowsPublication() else { return nil }
        guard let presentation = library.presentationLease(for: detail.identifier) else { return nil }
        guard let (session, projection) = exactContext(state, library, context) else { return nil }
        // A pull-to-refresh (`reloading`) re-projects and refetches the season's episodes like a failed-metadata
        // retry does, even though nothing the revision gate watches has changed.
        let retriesFailedMetadata = reloading
            || (error != nil && metadataRetryRequest != handledMetadataRetryRequest)
        if retriesFailedMetadata { handledMetadataRetryRequest = metadataRetryRequest }
        let seriesRevision = await projection.seriesRevision(for: detail.identifier)
        let metadataRevision = await projection.seriesMetadataRevision(for: detail.identifier)
        let detailRevision = detail.hashValue
        guard retriesFailedMetadata || seriesGate.shouldProject(
            store: ObjectIdentifier(projection), series: detail.identifier,
            season: selectedSeason, progressRevision: seriesRevision,
            metadataRevision: metadataRevision, detailRevision: detailRevision
        ) else {
            return heldSelection.flatMap { validCoords.contains($0) ? $0 : nil }
                ?? selections.first(where: { $0.coord.season == selectedSeason })?.coord
                ?? selections.first?.coord
        }
        return await project(ConfigureRun(
            state: state, library: library, context: context, projection: projection, session: session,
            presentation: presentation, detail: detail, heldSelection: heldSelection,
            allowsDiscovery: allowsDiscovery, allowsPublication: allowsPublication,
            retriesFailedMetadata: retriesFailedMetadata, detailRevision: detailRevision,
            onTargetResolved: onTargetResolved
        ))
    }

    /// Everything one `configure` call holds constant across its suspension points.
    private struct ConfigureRun {
        let state: MobileAppState
        let library: LibraryModel
        let context: MobileContentContext
        let projection: EpisodeLibraryModel
        let session: PairedLibrarySession?
        let presentation: LibraryModel.PresentationLease
        let detail: MediaDetail
        let heldSelection: EpisodeCoord?
        let allowsDiscovery: Bool
        let allowsPublication: @MainActor () -> Bool
        let retriesFailedMetadata: Bool
        let detailRevision: Int
        let onTargetResolved: (@MainActor (EpisodeCoord?) -> Void)?

        func commit(season: Int?) -> ProjectionCommit {
            ProjectionCommit(state: state, library: library, context: context, projection: projection,
                             detail: detail, season: season, detailRevision: detailRevision)
        }
    }

    /// What the refreshed projection selected, before it is published.
    private struct SelectionPlan {
        let refreshed: [EpisodeLibraryModel.EpisodeSelection]
        let target: EpisodeCoord?
        let season: Int?
        let valid: Set<EpisodeCoord>
        let isUnchanged: Bool
    }

    /// The exact paired/local authority, publication permission and task are all still the ones `run` started with.
    private func isCurrent(_ run: ConfigureRun) -> Bool {
        exactContext(run.state, run.library, run.context)?.1 === run.projection
            && run.allowsPublication() && !Task.isCancelled
    }

    private func project(_ run: ConfigureRun) async -> EpisodeCoord? {
        let detail = run.detail
        let projection = run.projection
        let settled = Perf.begin("mobile episode settled")
        let firstContent = selections.isEmpty ? Perf.begin("mobile episode first content") : nil
        var firstContentPublished = false
        defer {
            if Task.isCancelled { Perf.discard(settled) } else { Perf.end(settled, "configuration settled") }
            if let firstContent, !firstContentPublished { Perf.discard(firstContent) }
        }
        configurationLoadCount &+= 1
        guard await note(
            detail, state: run.state, session: run.session, projection: projection, library: run.library,
            whilePresenting: run.presentation
        ), isCurrent(run) else { return nil }
        guard await noteAiring(run) else { return nil }
        let refreshed = await projection.selections(for: detail.identifier)
        guard isCurrent(run) else { return nil }
        let refreshedState = await projection.seriesState(for: detail.identifier)
        guard isCurrent(run) else { return nil }
        let record = run.library.record(detail.identifier).map { [$0] } ?? []
        // Read this series' exact Continue Watching answer. The aggregate row can lead with another series, and an
        // upcoming answer is deliberately visible on Home but is not yet selectable on the title page.
        let projectedEntry = await projection.continueEntry(for: detail.identifier, library: record)
        let projected = projectedEntry.flatMap { $0.upcoming == nil ? $0.target.episode : nil }
        guard isCurrent(run) else { return nil }
        let valid = Set(refreshed.map(\.coord))
        let validSeasons = Set(refreshed.map { $0.coord.season })
        let held = run.heldSelection.flatMap { valid.contains($0) ? $0 : nil }
        let target = held ?? projected.flatMap { valid.contains($0) ? $0 : nil }
            ?? refreshed.first?.coord
        let season = selectedSeason.flatMap { number in
            validSeasons.contains(number) ? number : nil
        } ?? target?.season ?? validSeasons.min()
        let plan = SelectionPlan(
            refreshed: refreshed, target: target, season: season, valid: valid,
            isUnchanged: selections == refreshed && seriesState == refreshedState && selectedSeason == season
        )
        guard run.allowsPublication(), !Task.isCancelled else { return nil }
        publishSelections(refreshed)
        if let firstContent {
            Perf.end(firstContent, refreshed.isEmpty ? "empty projection" : "projection published")
            firstContentPublished = true
        }
        publishSeriesState(refreshedState)
        if selectedSeason != season { selectedSeason = season }
        let earlySelected = plan.season.flatMap { season in
            plan.target.flatMap { $0.season == season ? $0 : nil }
                ?? plan.refreshed.first(where: { $0.coord.season == season })?.coord
        } ?? plan.target
        run.onTargetResolved?(earlySelected)
        return await commitSelection(run, plan)
    }

    /// The episodes listed carry den-atlas's dates; the store needs the same dates to count the ones already out as
    /// aired, or an episode its service released before TMDB's date is left out of the list. False when the run was
    /// superseded meanwhile.
    private func noteAiring(_ run: ConfigureRun) async -> Bool {
        guard run.allowsDiscovery else { return true }
        await run.state.noteAiring(for: run.detail.identifier.id, in: run.projection)
        return isCurrent(run)
    }

    /// Publishes the season's episode rows (loading their names when discovery is allowed) and commits the
    /// projection; the coordinate returned is the one the view should select.
    private func commitSelection(_ run: ConfigureRun, _ plan: SelectionPlan) async -> EpisodeCoord? {
        let commit = run.commit(season: plan.season)
        guard let season = plan.season else {
            publishEpisodes([])
            guard await commitProjection(commit, allowsPublication: run.allowsPublication) else { return nil }
            return plan.target
        }
        let selected = plan.target.flatMap { $0.season == season ? $0 : nil }
            ?? plan.refreshed.first(where: { $0.coord.season == season })?.coord
        if !run.retriesFailedMetadata,
           plan.isUnchanged, !episodes.isEmpty || error != nil || !run.allowsDiscovery {
            guard await commitProjection(commit, allowsPublication: run.allowsPublication) else { return nil }
            return selected
        }
        guard run.allowsDiscovery else {
            publishEpisodes([])
            publishError(nil)
            guard await commitProjection(commit, allowsPublication: run.allowsPublication) else { return nil }
            return selected
        }

        guard isCurrent(run) else { return nil }
        let metadataLoadID = beginMetadataLoad()
        defer { finishMetadataLoad(metadataLoadID) }
        guard await loadEpisodeNames(run, season: season, valid: plan.valid, loadID: metadataLoadID) else {
            return nil
        }
        guard await commitProjection(commit, allowsPublication: run.allowsPublication) else { return nil }
        return selected
    }

    /// Fetches the season's episode names and publishes them, or the names-unavailable error. False means the load
    /// was superseded or cancelled and the caller must publish nothing further.
    private func loadEpisodeNames(_ run: ConfigureRun, season: Int, valid: Set<EpisodeCoord>,
                                  loadID: UUID) async -> Bool {
        do {
            let seriesID = run.detail.identifier.id
            let listed = try await run.state.discoveryClient.episodes(seriesID: seriesID, season: season)
            let loaded = await run.state.applyingAiring(to: listed, series: seriesID)
            guard metadataLoadID == loadID, isCurrent(run), selectedSeason == season else { return false }
            // Episodes not out yet stay too: they are the rows that say when the next one comes out.
            publishEpisodes(loaded.filter {
                valid.contains(EpisodeCoord(season: $0.seasonNumber, episode: $0.episodeNumber))
                    || $0.releaseNotice() != nil
            })
            publishError(nil)
        } catch is CancellationError {
            return false
        } catch {
            guard metadataLoadID == loadID, isCurrent(run), selectedSeason == season else { return false }
            publishEpisodes([])
            publishError(Self.metadataFailureMessageKey)
        }
        return true
    }

    /// Reopens only a failed metadata request. The view's task identity owns cancellation; the request id below
    /// prevents an older same-season answer from publishing after a newer retry has taken over.
    func requestMetadataRetry() {
        guard error != nil, !isLoadingMetadata else { return }
        metadataRetryRequest &+= 1
    }

    private func beginMetadataLoad() -> UUID {
        let id = UUID()
        metadataLoadID = id
        isLoadingMetadata = true
        return id
    }

    private func finishMetadataLoad(_ id: UUID) {
        guard metadataLoadID == id else { return }
        metadataLoadID = nil
        isLoadingMetadata = false
    }

    private func commitProjection(
        _ commit: ProjectionCommit,
        allowsPublication: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let progressRevision = await commit.projection.seriesRevision(for: commit.detail.identifier)
#if DEBUG
        await beforeProjectionCommit?()
#endif
        guard allowsPublication(), !Task.isCancelled,
              exactContext(commit.state, commit.library, commit.context)?.1 === commit.projection else {
            return false
        }
        let metadataRevision = await commit.projection.seriesMetadataRevision(for: commit.detail.identifier)
        guard allowsPublication(), !Task.isCancelled,
              exactContext(commit.state, commit.library, commit.context)?.1 === commit.projection else {
            return false
        }
        seriesGate.markProjected(
            store: ObjectIdentifier(commit.projection), series: commit.detail.identifier,
            season: commit.season,
            progressRevision: progressRevision, metadataRevision: metadataRevision,
            detailRevision: commit.detailRevision
        )
        return true
    }

    func configureCached(state: MobileAppState, library: LibraryModel, item: MediaItem,
                         context: MobileContentContext, heldSelection: EpisodeCoord?,
                         allowsPublication: @escaping @MainActor () -> Bool = { true }) async -> EpisodeCoord? {
        guard allowsPublication(),
              let (_, projection) = exactContext(state, library, context) else { return nil }
        let refreshed = await projection.selections(for: item.identifier)
        guard exactContext(state, library, context)?.1 === projection,
              allowsPublication(), !Task.isCancelled else { return nil }
        let valid = Set(refreshed.map(\.coord))
        let latest = refreshed.compactMap { value in value.updatedAt.map { (value.coord, $0) } }
            .max { $0.1 < $1.1 }?.0
        let target = heldSelection.flatMap { valid.contains($0) ? $0 : nil }
            ?? latest.flatMap { valid.contains($0) ? $0 : nil } ?? refreshed.first?.coord
        let seasons = Set(refreshed.map { $0.coord.season })
        publishSelections(refreshed)
        publishEpisodes([])
        publishSeriesState(nil)
        let nextSeason = selectedSeason.flatMap { seasons.contains($0) ? $0 : nil }
            ?? target?.season ?? seasons.min()
        if selectedSeason != nextSeason { selectedSeason = nextSeason }
        return target
    }

    @discardableResult
    // swiftlint:disable:next function_parameter_count
    func setWatched(_ watched: Bool, coord: EpisodeCoord, state: MobileAppState,
                    library: LibraryModel, item: MediaItem, context: MobileContentContext,
                    presentation supplied: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard !isBusy, validCoords.contains(coord),
              let presentation = supplied ?? library.presentationLease(for: item.identifier),
              let (session, projection) = exactContext(state, library, context) else { return false }
        isBusy = true
        defer { isBusy = false }
        var succeeded: Bool
        if let session {
            succeeded = await session.setEpisodeWatched(
                watched, series: item, coord: coord, in: projection, from: library,
                whilePresenting: presentation
            )
        } else {
            do {
                succeeded = try await projection.record(
                    series: item, season: coord.season, episode: coord.episode,
                    progress: watched ? 1 : 0, emitActivity: true
                )
            } catch { return false }
            let reconciliation = await reconcileLocalSeries(
                item, projection: projection, library: library, whilePresenting: presentation
            )
            succeeded = reconciliation.succeeded
            await state.publishLocalEpisodeChanges(from: projection)
        }
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshed = await projection.selections(for: item.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshedState = await projection.seriesState(for: item.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        publishSelections(refreshed)
        return succeeded
            && refreshed.first(where: { $0.coord == coord })?.isWatched == watched
            && library.isWatched(item.identifier) == (refreshedState?.isComplete == true)
    }

    @discardableResult
    // swiftlint:disable:next function_parameter_count
    func setWatched(_ watched: Bool, coord: EpisodeCoord, state: MobileAppState,
                    library: LibraryModel, detail: MediaDetail, context: MobileContentContext,
                    presentation supplied: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard !isBusy, validCoords.contains(coord),
              let presentation = supplied ?? library.presentationLease(for: detail.identifier),
              let (session, projection) = exactContext(state, library, context) else { return false }
        isBusy = true
        defer { isBusy = false }
        var succeeded: Bool
        if let session {
            succeeded = await session.setEpisodeWatched(
                watched, series: detail.asItem, coord: coord, in: projection, from: library,
                whilePresenting: presentation
            )
        } else {
            do {
                succeeded = try await projection.record(
                    series: detail.asItem, season: coord.season, episode: coord.episode,
                    progress: watched ? 1 : 0, emitActivity: true
                )
            } catch { return false }
            let reconciliation = await reconcileLocalSeries(
                detail.asItem, projection: projection, library: library, whilePresenting: presentation
            )
            succeeded = reconciliation.succeeded
            await state.publishLocalEpisodeChanges(from: projection)
        }
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshed = await projection.selections(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshedState = await projection.seriesState(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        publishSelections(refreshed)
        publishSeriesState(refreshedState)
        return succeeded
            && refreshed.first(where: { $0.coord == coord })?.isWatched == watched
            && library.isWatched(detail.identifier) == (refreshedState?.isComplete == true)
    }

}

extension MobileEpisodePresentation {
    @discardableResult
    func markSeries(state: MobileAppState, library: LibraryModel, detail: MediaDetail,
                    context: MobileContentContext,
                    presentation supplied: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard !isBusy, let presentation = supplied ?? library.presentationLease(for: detail.identifier),
              let (session, projection) = exactContext(state, library, context) else { return false }
        isBusy = true
        defer { isBusy = false }
        var succeeded: Bool
        if let session {
            succeeded = await session.markSeriesWatched(
                detail, in: projection, from: library, whilePresenting: presentation
            )
        } else {
            do { _ = try await projection.markSeriesWatched(detail) } catch { return false }
            let reconciliation = await reconcileLocalSeries(
                detail.asItem, projection: projection, library: library,
                whilePresenting: presentation
            )
            succeeded = reconciliation.succeeded
            await state.publishLocalEpisodeChanges(from: projection)
        }
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshed = await projection.selections(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshedState = await projection.seriesState(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        publishSelections(refreshed)
        publishSeriesState(refreshedState)
        return succeeded && refreshedState?.isComplete == true && library.isWatched(detail.identifier)
    }

    // The authority objects stay explicit at this mutation boundary, like the single-episode and series writes.
    @discardableResult
    // swiftlint:disable:next function_parameter_count
    func setSeasonWatched(_ watched: Bool, season: Int, state: MobileAppState,
                          library: LibraryModel, detail: MediaDetail,
                          context: MobileContentContext,
                          presentation supplied: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard !isBusy, let presentation = supplied ?? library.presentationLease(for: detail.identifier),
              let (session, projection) = exactContext(state, library, context) else { return false }
        isBusy = true
        defer { isBusy = false }
        var succeeded: Bool
        if let session {
            if watched {
                succeeded = await session.markSeasonWatched(
                    season, detail: detail, in: projection, from: library,
                    whilePresenting: presentation
                )
            } else {
                succeeded = await session.unwatchSeason(
                    season, detail: detail, in: projection, from: library,
                    whilePresenting: presentation
                )
            }
        } else {
            do {
                if watched {
                    succeeded = try await projection.markSeasonWatched(detail, season: season)
                } else {
                    succeeded = try await projection.unwatchSeason(detail.identifier, season: season)
                }
            } catch { return false }
            let reconciliation = await reconcileLocalSeries(
                detail.asItem, projection: projection, library: library,
                whilePresenting: presentation
            )
            succeeded = reconciliation.succeeded
            await state.publishLocalEpisodeChanges(from: projection)
        }
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshed = await projection.selections(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        publishSelections(refreshed)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshedState = await projection.seriesState(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        publishSeriesState(refreshedState)
        let seasonRows = refreshed.filter { $0.coord.season == season }
        return succeeded
            && !seasonRows.isEmpty && seasonRows.allSatisfy { $0.isWatched == watched }
            && library.isWatched(detail.identifier) == (refreshedState?.isComplete == true)
    }

    @discardableResult
    func resetSeries(state: MobileAppState, library: LibraryModel, detail: MediaDetail,
                     context: MobileContentContext,
                     presentation supplied: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard !isBusy, let presentation = supplied ?? library.presentationLease(for: detail.identifier),
              let (session, projection) = exactContext(state, library, context) else { return false }
        isBusy = true
        defer { isBusy = false }
        var succeeded: Bool
        if let session {
            succeeded = await session.unwatchSeries(
                detail.identifier, in: projection, from: library, whilePresenting: presentation
            )
        } else {
            do { _ = try await projection.unwatchAll(detail.identifier) } catch { return false }
            succeeded = await library.markUnwatched(
                detail.identifier, whilePresenting: presentation
            )
            await state.publishLocalEpisodeChanges(from: projection)
        }
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshed = await projection.selections(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshedState = await projection.seriesState(for: detail.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        publishSelections(refreshed)
        publishSeriesState(refreshedState)
        return succeeded && refreshed.allSatisfy { !$0.isWatched }
            && !library.isWatched(detail.identifier)
    }

    @discardableResult
    func resetSeries(state: MobileAppState, library: LibraryModel, item: MediaItem,
                     context: MobileContentContext,
                     presentation supplied: LibraryModel.PresentationLease? = nil) async -> Bool {
        guard !isBusy, let presentation = supplied ?? library.presentationLease(for: item.identifier),
              let (session, projection) = exactContext(state, library, context) else { return false }
        isBusy = true
        defer { isBusy = false }
        var succeeded: Bool
        if let session {
            succeeded = await session.unwatchSeries(
                item.identifier, in: projection, from: library, whilePresenting: presentation
            )
        } else {
            do { _ = try await projection.unwatchAll(item.identifier) } catch { return false }
            succeeded = await library.markUnwatched(
                item.identifier, whilePresenting: presentation
            )
            await state.publishLocalEpisodeChanges(from: projection)
        }
        guard exactContext(state, library, context)?.1 === projection else { return false }
        let refreshed = await projection.selections(for: item.identifier)
        guard exactContext(state, library, context)?.1 === projection else { return false }
        publishSelections(refreshed)
        return succeeded && refreshed.allSatisfy { !$0.isWatched }
            && !library.isWatched(item.identifier)
    }

    var validCoords: Set<EpisodeCoord> { Set(selections.map(\.coord)) }

    /// The season's rows: the episodes the library knows, then those listed but not out yet (`EpisodeListing`).
    func listedCoords(season: Int) -> [EpisodeCoord] {
        EpisodeListing.coords(season: season, known: selections.map(\.coord), listed: episodes)
    }

    private func publishSelections(_ next: [EpisodeLibraryModel.EpisodeSelection]) {
        if selections != next { selections = next }
    }

    private func publishEpisodes(_ next: [Episode]) {
        if episodes != next { episodes = next }
    }

    private func publishSeriesState(_ next: SeriesWatchState?) {
        if seriesState != next { seriesState = next }
    }

    private func publishError(_ next: String?) {
        if error != next { error = next }
    }

    private func note(_ detail: MediaDetail, state: MobileAppState, session: PairedLibrarySession?,
                      projection: EpisodeLibraryModel, library: LibraryModel,
                      whilePresenting presentation: LibraryModel.PresentationLease) async -> Bool {
        if let session {
            return await session.noteEpisodeDetail(
                detail, in: projection, from: library, whilePresenting: presentation
            )
        }
        do {
            guard library.permitsPresentation(presentation, for: detail.identifier),
                  !Task.isCancelled else { return false }
            let metadataChanged = try await projection.note(detail)
            guard library.permitsPresentation(presentation, for: detail.identifier),
                  !Task.isCancelled else { return false }
            let reconciliation = await reconcileLocalSeries(
                detail.asItem, projection: projection, library: library,
                whilePresenting: presentation
            )
            if metadataChanged { await state.publishLocalEpisodeChanges(from: projection) }
            let finalState = await projection.seriesState(for: detail.identifier)
            return reconciliation.succeeded
                && library.permitsPresentation(presentation, for: detail.identifier)
                && (finalState?.isComplete != true || library.isWatched(detail.identifier))
        } catch { return false }
    }

    private func exactContext(_ state: MobileAppState, _ library: LibraryModel,
                              _ context: MobileContentContext)
        -> (PairedLibrarySession?, EpisodeLibraryModel)? {
        guard context.isCurrent(in: state, library: library) else { return nil }
        if let session = state.pairedLibrarySession, session.status == .ready,
           session.library === library, let projection = session.episodes {
            return (session, projection)
        }
        guard state.isContinuingLocally, state.localLibrary === library,
              let projection = state.localEpisodes else { return nil }
        return (nil, projection)
    }

    private func reconcileLocalSeries(_ item: MediaItem, projection: EpisodeLibraryModel,
                                      library: LibraryModel,
                                      whilePresenting presentation: LibraryModel.PresentationLease) async
        -> (succeeded: Bool, state: SeriesWatchState?) {
        guard let state = await projection.seriesState(for: item.identifier) else { return (true, nil) }
        if state.isComplete {
            return (
                await library.syncSeriesWatched(
                    item, isComplete: true, whilePresenting: presentation
                ),
                state
            )
        } else if library.isWatched(item.identifier) {
            return (
                await library.markUnwatched(
                    item.identifier, whilePresenting: presentation
                ),
                state
            )
        }
        return (true, state)
    }
}

struct MobileSeriesRevisionGate {
    private var key: Key?
    private struct Key: Equatable {
        let store: ObjectIdentifier
        let series: MediaIdentifier
        let season: Int?
        let progressRevision: Int?
        let metadataRevision: Int?
        let detailRevision: Int
    }

    /// True means the caller must project. False means only another series/global store revision changed.
    func shouldProject(
        store: ObjectIdentifier, series: MediaIdentifier, season: Int?, progressRevision: Int?,
        metadataRevision: Int?, detailRevision: Int
    ) -> Bool {
        let next = Key(
            store: store, series: series, season: season, progressRevision: progressRevision,
            metadataRevision: metadataRevision, detailRevision: detailRevision
        )
        return key != next
    }

    mutating func markProjected(
        store: ObjectIdentifier, series: MediaIdentifier, season: Int?, progressRevision: Int?,
        metadataRevision: Int?, detailRevision: Int
    ) {
        key = Key(
            store: store, series: series, season: season, progressRevision: progressRevision,
            metadataRevision: metadataRevision, detailRevision: detailRevision
        )
    }
}

private struct MobileSeriesProjectionRevision: Hashable {
    let progress: Int?
    let metadata: Int?
}

/// A no-network selector for restricted profiles. It exposes only coordinates already present in the
/// profile-scoped synced projection, so it cannot invent or reveal future episodes.
struct MobileCachedEpisodeSection: View {
    let state: MobileAppState
    let library: LibraryModel
    let item: MediaItem
    let context: MobileContentContext
    @Binding var selectedEpisode: EpisodeCoord?
    let onPlay: (EpisodeCoord) -> Void
    @State private var model = MobileEpisodePresentation()
    @State private var confirmsReset = false
    @State private var projectedSeriesRevision: Int?
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    @State private var mutationOutcome: MobileTitleMutationOutcome?
    private static let artworkWidth: CGFloat = 126

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Synced Episodes").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if model.selections.contains(where: { $0.progress > 0 }) {
                Button(role: .destructive) { confirmsReset = true } label: {
                    Label("Unwatch All", systemImage: "arrow.uturn.backward")
                }
                    .buttonStyle(.denGlass)
                    .disabled(model.isBusy)
            }
            if model.selections.isEmpty {
                Text("No episode progress has synced for this profile yet.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                seasonPicker
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                    ForEach(visibleSelections) { selection in
                        cachedCard(selection)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: 900, alignment: .leading)
        .task(id: "\(configurationKey):active=\(presentationActivity.allowsWork)") {
            guard presentationActivity.allowsWork else { return }
            let selection = await model.configureCached(
                state: state, library: library, item: item, context: context,
                heldSelection: selectedEpisode,
                allowsPublication: { presentationActivity.allowsWork }
            )
            guard presentationActivity.allowsWork, !Task.isCancelled else { return }
            selectedEpisode = selection
        }
        .task(id: "\(episodeStoreRevision):active=\(presentationActivity.allowsWork)") {
            guard presentationActivity.allowsWork else { return }
            await refreshProjectedSeriesRevision()
        }
        .confirmationDialog("Mark every episode unwatched?", isPresented: $confirmsReset) {
            Button("Unwatch All Episodes", role: .destructive) {
                mutate(.seen) { presentation in
                    await model.resetSeries(
                        state: state, library: library, item: item, context: context,
                        presentation: presentation
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears episode progress for this profile on every linked Den device.")
        }
        .mobileTitleMutationAlert(mutationOutcome, locale: locale)
        .onChange(of: mutationAuthorityKey) { _, _ in retireMutation() }
        .onDisappear { retireMutation() }
    }

    private var seasonPicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(seasons, id: \.self) { season in
                    Button("Season \(season)") {
                        model.selectedSeason = season
                        selectedEpisode = model.selections.first { $0.coord.season == season }?.coord
                    }
                    .buttonStyle(.denGlass)
                    .accessibilityAddTraits(model.selectedSeason == season ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func cachedCard(_ selection: EpisodeLibraryModel.EpisodeSelection) -> some View {
        return HStack(spacing: 12) {
            Button { onPlay(selection.coord) } label: {
                HStack(spacing: 12) {
                    ZStack(alignment: .bottom) {
                        MobileArtwork(
                            url: TMDBImage().poster(
                                item.posterPath,
                                DenImagePipeline.posterSize(displayWidth: Self.artworkWidth, displayScale: displayScale)
                            ),
                            title: "Episode \(selection.coord.episode)"
                        )
                        if selection.isWatched {
                            Color.black.opacity(0.35).allowsHitTesting(false)
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white).shadow(radius: 3)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                .padding(7)
                        }
                        if selection.progress > 0.02 {
                            ProgressView(value: selection.isWatched ? 1 : selection.progress)
                                .tint(.white).padding(6)
                        }
                    }
                    .frame(width: Self.artworkWidth).aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    Text("Episode \(selection.coord.episode)")
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play episode \(selection.coord.episode)")
            .accessibilityIdentifier(
                "mobile_episode_play_s\(selection.coord.season)_e\(selection.coord.episode)"
            )
            Button(selection.isWatched ? "Seen" : "Mark Seen") {
                mutate(.episodeSeen) { presentation in
                    await model.setWatched(
                        !selection.isWatched, coord: selection.coord, state: state,
                        library: library, item: item, context: context,
                        presentation: presentation
                    )
                }
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy)
        }
        .padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var seasons: [Int] { Set(model.selections.map { $0.coord.season }).sorted() }
    private var visibleSelections: [EpisodeLibraryModel.EpisodeSelection] {
        model.selections.filter { $0.coord.season == model.selectedSeason }
    }
    private var configurationKey: String {
        "\(item.identifier.id.rawValue):\(projectedSeriesRevision ?? Int.min)"
    }
    private var episodeStoreRevision: Int {
        state.pairedLibrarySession?.episodeRevision ?? state.localEpisodeRevision
    }
    private func refreshProjectedSeriesRevision() async {
        guard presentationActivity.allowsWork, let projection = episodeProjection else { return }
        let next = await projection.seriesRevision(for: item.identifier)
        guard presentationActivity.allowsWork, !Task.isCancelled else { return }
        if projectedSeriesRevision != next { projectedSeriesRevision = next }
    }
    private var episodeProjection: EpisodeLibraryModel? {
        if let session = state.pairedLibrarySession, session.status == .ready,
           session.library === library { return session.episodes }
        guard state.isContinuingLocally, state.localLibrary === library else { return nil }
        return state.localEpisodes
    }

    private func mutate(
        _ action: MobileTitleMutationAction,
        operation: @escaping @MainActor (LibraryModel.PresentationLease) async -> Bool
    ) {
        guard let presentation = library.presentationLease(for: item.identifier) else { return }
        let receipt = MobileTitleMutationOutcome.acquire(&mutationOutcome)
        receipt.perform(action: action, whileCurrent: {
            context.isCurrent(in: state, library: library)
                && library.permitsPresentation(presentation)
        }, operation: { await operation(presentation) })
    }

    private func retireMutation() {
        mutationOutcome?.retire()
        mutationOutcome = nil
    }

    private var mutationAuthorityKey: String {
        _ = library.presentationRevision
        return "\(ObjectIdentifier(library)):\(context.authority):"
            + library.presentationAuthorityRevision(for: item.identifier)
    }
}

/// What a season download pass did: the counts, then the episodes kept as wanted downloads.
struct MobileSeasonDownloadSummary: View {
    let queued: Int
    let existing: Int
    let unavailable: Int
    let waiting: Int
    let locale: Locale

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(MobileLocalization.format(
                unavailable > 0
                    ? "%lld queued · %lld already in Downloads · %lld unavailable"
                    : "%lld queued · %lld already in Downloads",
                locale: locale, Int64(queued), Int64(existing), Int64(unavailable)
            ))
            if waiting > 0 {
                Text(MobileLocalization.format(
                    "%lld waiting for a release — Den keeps looking", locale: locale, Int64(waiting)
                ))
            }
        }
        .font(.footnote).foregroundStyle(MobileTheme.muted)
    }
}

/// Web's `DetailTabs`: tabs while their intrinsic width fits, otherwise one season menu. `ViewThatFits` makes
/// the decision from the real localized labels and available iPhone/iPad width instead of a brittle season count.
struct MobileSeasonPicker: View {
    let seasons: [Season]
    let selectedSeason: Int?
    var accessibilityID = "mobile_season_picker"
    let onSelect: (Season) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tabs
            menu
        }
        .accessibilityIdentifier(accessibilityID)
    }

    private var tabs: some View {
        HStack(spacing: seasons.count > 6 ? 8 : 4) {
            ForEach(seasons) { season in
                let selected = selectedSeason == season.seasonNumber
                Button { onSelect(season) } label: {
                    Text(title(season))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? MobileTheme.foreground : MobileTheme.muted)
                        .lineLimit(1)
                        .padding(.horizontal, seasons.count > 6 ? 14 : 16)
                        .frame(minHeight: 44)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: seasons.count > 6 ? 22 : 10)
                                    .fill(.white.opacity(0.16))
                                    .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
                            }
                        }
                        .overlay {
                            if seasons.count > 6 { Capsule().stroke(MobileTheme.line, lineWidth: 1) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("\(accessibilityID)_tab_\(season.seasonNumber)")
            }
        }
        .padding(seasons.count > 6 ? 3 : 4)
        .background {
            if seasons.count <= 6 { RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.07)) }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var menu: some View {
        Menu {
            ForEach(seasons) { season in
                Button { onSelect(season) } label: {
                    let countText = AppLocalization.episodes(season.episodeCount, locale: locale)
                    Text("\(title(season)) · \(countText)")
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(current.map(title) ?? MobileLocalization.string("Season", locale: locale))
                    .font(.subheadline.weight(.semibold))
                Image(systemName: "chevron.down").font(.caption.bold())
            }
            .foregroundStyle(MobileTheme.foreground)
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(.white.opacity(0.1), in: Capsule())
            .overlay { Capsule().stroke(MobileTheme.line, lineWidth: 1) }
        }
        .accessibilityLabel("Season")
        .accessibilityValue(current.map(title) ?? "")
        .accessibilityIdentifier("\(accessibilityID)_menu")
    }

    private var current: Season? { seasons.first { $0.seasonNumber == selectedSeason } }
    private func title(_ season: Season) -> String {
        season.name.isEmpty
            ? MobileLocalization.format("Season %lld", locale: locale, Int64(season.seasonNumber))
            : season.name
    }
}

struct MobileEpisodeSection: View {
    let state: MobileAppState
    let library: LibraryModel
    let detail: MediaDetail
    let context: MobileContentContext
    let allowsDiscovery: Bool
    @Binding var selectedEpisode: EpisodeCoord?
    let playTargets: [LibraryDeviceDirectory.Device]
    let canDownloadSeason: Bool
    let downloadPhase: MobileDownloadCoordinator.Phase
    let onPlay: (EpisodeCoord) -> Void
    let onPlayOnTV: (EpisodeCoord, LibraryDeviceDirectory.Device) -> Void
    let onSources: (EpisodeCoord) -> Void
    /// The episode's sources asked for again past the addon's caches.
    let onRecheckSources: (EpisodeCoord) -> Void
    let onBrowseSources: () -> Void
    let onDownloadSeason: (Int) -> Void
    /// Download one episode; nil where nothing can download.
    let onDownload: ((EpisodeCoord) -> Void)?
    /// The episodes already in this library's Downloads.
    let downloadedEpisodes: Set<EpisodeCoord>
    let model: MobileEpisodePresentation
    /// Deterministic mounted-view tests observe the same receipt that owns the visible Retry alert.
    var mutationOutcomeForTesting: MobileTitleMutationOutcome? = nil
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @State private var artworkPrefetcher = ImagePrefetcher(maxConcurrentRequestCount: 4)
    @State private var confirmsSeasonReset = false
    @State private var visibleEpisodeLimit = MobileDetailAdmission.initialEpisodes
    @State private var projectedSeriesRevision: MobileSeriesProjectionRevision?
    @State private var mutationOutcome: MobileTitleMutationOutcome?
    private let images = TMDBImage()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading
            seasonPicker
            seasonDownloadFeedback
            if let error = model.error {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Label(MobileLocalization.string(error, locale: locale),
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(MobileTheme.danger)
                    Spacer(minLength: 0)
                    Button(action: retryEpisodeMetadata) {
                        if model.isLoadingMetadata {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Retry")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isLoadingMetadata)
                    .accessibilityLabel("Retry")
                    .accessibilityIdentifier("mobile_episode_metadata_retry")
                }
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                MobileWindowedLazyVGrid(
                    visibleCoords, id: { $0 }, columns: [GridItem(.flexible(minimum: 0))],
                    alignment: .leading, spacing: 8
                ) { coord in
                    episodeCard(coord)
                } placeholder: { _ in episodePlaceholder }
                if hasMoreEpisodes {
                    ProgressView()
                        .accessibilityLabel("Loading more episodes")
                        .frame(maxWidth: .infinity)
                        .id("episodes-\(visibleEpisodeLimit)")
                        .onAppear {
                            let paging = Perf.begin("mobile episode scroll paging")
                            visibleEpisodeLimit = MobileDetailAdmission.next(
                                visibleEpisodeLimit, total: selectedSeasonEpisodeCount,
                                step: MobileDetailAdmission.episodeStep
                            )
                            _ = Perf.end(paging, "admitted next episode slice")
                        }
                }
            }
        }
        .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
        .frame(maxWidth: 900, alignment: .leading)
        .task(id: "\(configurationKey):retry=\(model.metadataRetryRequest):active=\(presentationActivity.allowsWork)") {
            guard presentationActivity.allowsWork else { return }
            let selection = await model.configure(
                state: state, library: library, detail: detail, context: context,
                allowsDiscovery: allowsDiscovery,
                heldSelection: selectedEpisode,
                allowsPublication: { presentationActivity.allowsWork }
            )
            guard presentationActivity.allowsWork, !Task.isCancelled else { return }
            selectedEpisode = selection
        }
        .task(id: "\(episodeStoreRevision):active=\(presentationActivity.allowsWork)") {
            guard presentationActivity.allowsWork else { return }
            await refreshProjectedSeriesRevision()
        }
        .onChange(of: episodeArtworkSignature, initial: true) { _, _ in prefetchEpisodeArtwork() }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if active { prefetchEpisodeArtwork() } else { artworkPrefetcher.stopPrefetching() }
        }
        .onChange(of: model.selectedSeason) { _, _ in
            visibleEpisodeLimit = MobileDetailAdmission.initialEpisodes
        }
        .mobileTitleMutationAlert(mutationOutcomeForTesting ?? mutationOutcome, locale: locale)
        .onChange(of: mutationAuthorityKey) { _, _ in retireMutation() }
        .onDisappear { retireMutation() }
        .onDisappear { artworkPrefetcher.stopPrefetching() }
        .confirmationDialog("Mark this season unwatched?", isPresented: $confirmsSeasonReset) {
            Button("Mark Season Unwatched", role: .destructive) { setSelectedSeasonWatched(false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This clears episode progress for this season on every linked Den device.")
        }
    }

    private func retryEpisodeMetadata() {
        model.requestMetadataRetry()
    }

#if DEBUG
    /// Mounted-view regressions invoke the Retry control's exact action without depending on UIKit's synthesized
    /// SwiftUI accessibility hierarchy, which is not stable in an in-process host.
    func retryEpisodeMetadataForTesting() {
        retryEpisodeMetadata()
    }
#endif

    private var heading: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Episodes").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Text(episodeSummary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.isBusy {
                    ProgressView().controlSize(.small).accessibilityLabel("Updating episodes")
                }
            }
        }
    }

    private var seasonPicker: some View {
        HStack(spacing: 8) {
            MobileSeasonPicker(seasons: airedSeasons, selectedSeason: model.selectedSeason) { season in
                model.selectedSeason = season.seasonNumber
                selectedEpisode = nil
            }
            Spacer(minLength: 0)
            Button(action: onBrowseSources) {
                Image(systemName: "list.bullet.rectangle").frame(width: 44, height: 44)
            }
            .buttonStyle(MobileQuietActionButtonStyle())
            .disabled(!hasSourceActionEpisode)
            .accessibilityLabel("Sources")
            .accessibilityHint("Choose an episode and release")
            .accessibilityIdentifier("mobile_detail_sources")
            seasonDownloadButton
            seasonSeenButton
        }
    }

    @ViewBuilder private var seasonDownloadButton: some View {
        if canDownloadSeason, let season = model.selectedSeason, season > 0 {
            Button { onDownloadSeason(season) } label: {
                if case .preparingSeason = downloadPhase {
                    ProgressView().controlSize(.small).frame(width: 44, height: 44)
                } else {
                    Image(systemName: "arrow.down.to.line").frame(width: 44, height: 44)
                }
            }
            .buttonStyle(MobileQuietActionButtonStyle())
            .disabled(isPreparingSeasonDownload || model.isBusy)
            .accessibilityLabel("Download Season \(season)")
            .accessibilityIdentifier("mobile_season_download")
        }
    }

    @ViewBuilder private var seasonDownloadFeedback: some View {
        switch downloadPhase {
        case .preparingSeason(let checked, let total):
            Text(MobileLocalization.format("Preparing season: %lld of %lld", locale: locale,
                                           Int64(checked), Int64(total)))
                .font(.footnote).foregroundStyle(MobileTheme.muted)
        case .seasonQueued(let queued, let existing, let unavailable, let waiting):
            MobileSeasonDownloadSummary(queued: queued, existing: existing, unavailable: unavailable,
                                        waiting: waiting, locale: locale)
        default:
            EmptyView()
        }
    }

    private var isPreparingSeasonDownload: Bool {
        if case .preparingSeason = downloadPhase { return true }
        return false
    }

    @ViewBuilder private var seasonSeenButton: some View {
        if let season = model.selectedSeason {
            let values = model.selections.filter { $0.coord.season == season }
            let action = MobileDetailPlaybackPresentation.seasonSeenAction(
                progress: values.map(\.progress)
            )
            Button {
                if action.isSeen {
                    confirmsSeasonReset = true
                } else {
                    setSelectedSeasonWatched(true)
                }
            } label: {
                Image(systemName: action.symbol)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(MobileQuietActionButtonStyle(selected: action.isSeen))
            .disabled(model.isBusy || values.isEmpty)
            .accessibilityLabel(action.accessibilityLabel)
            .accessibilityIdentifier("mobile_season_seen")
        }
    }

    private func setSelectedSeasonWatched(_ watched: Bool, requiresActivePresentation: Bool = true) {
        guard let season = model.selectedSeason else { return }
        mutate(.seasonSeen, requiresActivePresentation: requiresActivePresentation) { presentation in
            await model.setSeasonWatched(
                watched, season: season, state: state, library: library,
                detail: detail, context: context, presentation: presentation
            )
        }
    }

#if DEBUG
    /// Exercises the mounted button's exact desired-state action without walking UIKit's synthesized accessibility
    /// hierarchy, which is not stable for SwiftUI controls in an in-process test host.
    func setSelectedSeasonWatchedForTesting(_ watched: Bool) {
        setSelectedSeasonWatched(watched, requiresActivePresentation: false)
    }
#endif

    // Poster, progress and actions intentionally share one episode projection.
    // swiftlint:disable:next function_body_length
    private func episodeCard(_ coord: EpisodeCoord) -> some View {
        let episode = model.episodes.first {
            $0.seasonNumber == coord.season && $0.episodeNumber == coord.episode
        }
        let allowsSourceActions = episode?.airWindow().resolves ?? true
        let progress = model.selections.first { $0.coord == coord }
        return HStack(alignment: .top, spacing: 12) {
            Button {
                MobileEpisodeSourceActionPolicy.perform(coord, in: model.episodes) { onPlay(coord) }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    ZStack(alignment: .topLeading) {
                        MobileArtwork(
                            url: images.still(episode?.stillPath, .w500)
                                ?? images.backdrop(detail.backdropPath, .w780),
                            title: episodeTitle(episode, number: coord.episode)
                        )
                        Text("\(coord.episode)")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
                            .padding(6)
                        if progress?.isWatched == true {
                            Color.black.opacity(0.35).allowsHitTesting(false)
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white).shadow(radius: 3)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                .padding(7)
                        }
                        if let progress, progress.progress > 0.02 {
                            ProgressView(value: progress.isWatched ? 1 : progress.progress).tint(.white)
                                .padding(6)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    }
                    .frame(width: episodeArtworkWidth)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    VStack(alignment: .leading, spacing: 6) {
                        Text(episodeTitle(episode, number: coord.episode)).font(.headline).lineLimit(2)
                        let facts = [
                            episode?.runtime.map {
                                MobileLocalization.format("%lld min", locale: locale, Int64($0))
                            },
                            // Not out yet: den-atlas's day and service ("Out Fri 6 Nov on Paramount+"), else
                            // TMDB's date; once out, the date it came out.
                            episode.flatMap { $0.releaseNotice()?.text(locale: locale) }
                                ?? episode?.airDate.map {
                                    $0.formatted(.dateTime.month(.abbreviated).day().year().locale(locale))
                                }
                        ].compactMap { $0 }
                        if !facts.isEmpty {
                            Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                        if let overview = episode?.overview, !overview.isEmpty {
                            Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            // Further out than a week nothing can have been released yet, as on the TV and the web.
            .disabled(!allowsSourceActions)
            .accessibilityLabel(MobileLocalization.format(
                "Play %@", locale: locale, episodeTitle(episode, number: coord.episode)
            ))
            .accessibilityIdentifier("mobile_episode_play_s\(coord.season)_e\(coord.episode)")

            Menu {
                episodeActions(coord, progress: progress)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(MobileTheme.muted)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
                    .accessibilityLabel("More actions")
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy || !model.validCoords.contains(coord))
        }
        .padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // A long-press anywhere on the row opens the ⋯ menu's actions; the ⋯ stays as the visible way there.
        .contextMenu {
            if !model.isBusy, model.validCoords.contains(coord) {
                episodeActions(coord, progress: progress)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if allowsSourceActions {
                Button {
                    MobileEpisodeSourceActionPolicy.perform(coord, in: model.episodes) { onPlay(coord) }
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                .tint(MobileTheme.swipeAction)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                mutate(.episodeSeen) { presentation in
                    await model.setWatched(
                        !(progress?.isWatched ?? false), coord: coord, state: state,
                        library: library, detail: detail, context: context,
                        presentation: presentation
                    )
                }
            } label: {
                Label(progress?.isWatched == true ? "Unwatched" : "Seen",
                      systemImage: progress?.isWatched == true ? "eye.slash" : "checkmark")
            }
            .tint(progress?.isWatched == true ? MobileTheme.line : MobileTheme.swipeAction)
        }
        .accessibilityElement(children: .contain)
    }

    /// The episode's options, as the web's episode ⋯ offers them; both the ⋯ and a long-press on the row show these.
    @ViewBuilder private func episodeActions(
        _ coord: EpisodeCoord, progress: EpisodeLibraryModel.EpisodeSelection?
    ) -> some View {
        if MobileEpisodeSourceActionPolicy.allows(coord, in: model.episodes) {
            Button("Play", systemImage: "play.fill") {
                MobileEpisodeSourceActionPolicy.perform(coord, in: model.episodes) { onPlay(coord) }
            }
            if !playTargets.isEmpty {
                Menu("Play on TV", systemImage: "play.tv") {
                    ForEach(playTargets) { target in
                        Button(MobilePlaybackModel.name(for: target)) {
                            MobileEpisodeSourceActionPolicy.perform(coord, in: model.episodes) {
                                onPlayOnTV(coord, target)
                            }
                        }
                    }
                }
            }
            Button("Sources", systemImage: "list.bullet.rectangle") {
                MobileEpisodeSourceActionPolicy.perform(coord, in: model.episodes) { onSources(coord) }
            }
            Button("Check for sources again", systemImage: "arrow.clockwise") {
                MobileEpisodeSourceActionPolicy.perform(coord, in: model.episodes) { onRecheckSources(coord) }
            }
            if let onDownload {
                let queued = downloadedEpisodes.contains(coord)
                Button(queued ? "Downloaded" : "Download", systemImage: "arrow.down.to.line") {
                    MobileEpisodeSourceActionPolicy.perform(coord, in: model.episodes) { onDownload(coord) }
                }
                .disabled(queued)
            }
        }
        Button(progress?.isWatched == true ? "Mark Unwatched" : "Mark Seen",
               systemImage: progress?.isWatched == true ? "eye.slash" : "checkmark.circle") {
            mutate(.episodeSeen) { presentation in
                await model.setWatched(
                    !(progress?.isWatched ?? false), coord: coord, state: state,
                    library: library, detail: detail, context: context,
                    presentation: presentation
                )
            }
        }
    }

    private func mutate(
        _ action: MobileTitleMutationAction,
        requiresActivePresentation: Bool = true,
        operation: @escaping @MainActor (LibraryModel.PresentationLease) async -> Bool
    ) {
        guard let presentation = library.presentationLease(for: detail.identifier) else { return }
        let receipt = mutationOutcomeForTesting ?? MobileTitleMutationOutcome.acquire(&mutationOutcome)
        receipt.perform(action: action, whileCurrent: {
            (!requiresActivePresentation || presentationActivity.allowsWork)
                && context.isCurrent(in: state, library: library)
                && library.permitsPresentation(presentation)
        }, operation: { await operation(presentation) })
    }

    private func retireMutation() {
        mutationOutcomeForTesting?.retire()
        mutationOutcome?.retire()
        mutationOutcome = nil
    }

    private var mutationAuthorityKey: String {
        _ = library.presentationRevision
        return "\(ObjectIdentifier(library)):\(context.authority):"
            + library.presentationAuthorityRevision(for: detail.identifier)
    }

    private var episodeSummary: String {
        let seasons = detail.seasons.filter { $0.seasonNumber > 0 && $0.episodeCount > 0 }
        let total = seasons.reduce(0) { $0 + $1.episodeCount }
        let shape = [AppLocalization.seasons(seasons.count, locale: locale),
                     AppLocalization.episodes(total, locale: locale)].joined(separator: " · ")
        guard let state = model.seriesState, state.totalCount > 0 else { return shape }
        let watched = state.isComplete
            ? MobileLocalization.string("All watched", locale: locale)
            : MobileLocalization.format("%lld of %lld watched", locale: locale,
                                        Int64(state.watchedCount), Int64(state.totalCount))
        return "\(shape) · \(watched)"
    }

    private var hasSourceActionEpisode: Bool {
        let blocked = MobileEpisodeSourceActionPolicy.blockedCoordinates(in: model.episodes)
        return model.selections.contains { !blocked.contains($0.coord) }
    }

    private func episodeTitle(_ episode: Episode?, number: Int) -> String {
        guard let episode, !episode.name.isEmpty else {
            return MobileLocalization.format("Episode %lld", locale: locale, Int64(number))
        }
        return episode.name
    }

    private var episodeArtworkWidth: CGFloat { horizontalSizeClass == .regular ? 220 : 126 }

    /// Keep retired rows geometrically identical to a real episode card, including Dynamic Type text growth.
    /// A fixed image-derived height makes the list jump when a distant card is admitted.
    private var episodePlaceholder: some View {
        HStack(alignment: .top, spacing: 12) {
            Color.clear
                .frame(width: episodeArtworkWidth)
                .aspectRatio(16 / 9, contentMode: .fit)
            VStack(alignment: .leading, spacing: 6) {
                Text("Episode title").font(.headline).lineLimit(2)
                Text("Runtime · Air date").font(.caption).lineLimit(1)
                Text("Episode overview can occupy two lines of space.")
                    .font(.caption).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: 40, height: 40)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hidden()
        .accessibilityHidden(true)
    }

    private var episodeArtworkSignature: [String] {
        model.episodes.compactMap(\.stillPath) + [detail.backdropPath ?? ""]
    }

    /// Web requests w500 for Retina episode rows and begins nearby images before they enter the viewport. Match
    /// that URL exactly, capped to the first two screenfuls of the selected season.
    private func prefetchEpisodeArtwork() {
        artworkPrefetcher.stopPrefetching()
        guard presentationActivity.allowsWork else { return }
        let fallback = images.backdrop(detail.backdropPath, .w780)
        let urls = model.episodes.prefix(10).compactMap { episode in
            images.still(episode.stillPath, .w500) ?? fallback
        }
        artworkPrefetcher.startPrefetching(with: urls)
    }

    private var visibleCoords: [EpisodeCoord] {
        guard let season = model.selectedSeason else { return [] }
        return Array(model.listedCoords(season: season).prefix(visibleEpisodeLimit))
    }
    private var hasMoreEpisodes: Bool {
        selectedSeasonEpisodeCount > visibleEpisodeLimit
    }
    private var selectedSeasonEpisodeCount: Int {
        guard let season = model.selectedSeason else { return 0 }
        return model.listedCoords(season: season).count
    }
    private var airedSeasons: [Season] {
        let numbers = Set(model.selections.map { $0.coord.season })
        return numbers.sorted().map { number in
            detail.seasons.first { $0.seasonNumber == number }
                ?? Season(id: TMDBID(number), seasonNumber: number, name: "Season \(number)", overview: "",
                          posterPath: nil, episodeCount: 0, airDate: nil)
        }
    }
    private var configurationKey: String {
        "\(detail.identifier.id.rawValue):\(model.selectedSeason ?? -1):" +
            "\(projectedSeriesRevision?.hashValue ?? Int.min):\(detail.hashValue)"
    }
    private var episodeStoreRevision: Int {
        state.pairedLibrarySession?.episodeRevision ?? state.localEpisodeRevision
    }
    private func refreshProjectedSeriesRevision() async {
        guard presentationActivity.allowsWork, let projection = episodeProjection else { return }
        let next = MobileSeriesProjectionRevision(
            progress: await projection.seriesRevision(for: detail.identifier),
            metadata: await projection.seriesMetadataRevision(for: detail.identifier)
        )
        guard presentationActivity.allowsWork, !Task.isCancelled else { return }
        if projectedSeriesRevision != next { projectedSeriesRevision = next }
    }
    private var episodeProjection: EpisodeLibraryModel? {
        if let session = state.pairedLibrarySession, session.status == .ready,
           session.library === library { return session.episodes }
        guard state.isContinuingLocally, state.localLibrary === library else { return nil }
        return state.localEpisodes
    }
}
