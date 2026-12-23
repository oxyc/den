import DenKit
import DenLibraryClient
import Foundation
import Observation
// swiftlint:disable file_length

/// The Watched collection as the Watchlist draws it: the merged records, those records by id for the per-card
/// lookups, and which series have been started.
struct WatchedSnapshot: Sendable, Equatable {
    let collections: EpisodeLibraryCollections
    let byID: [MediaIdentifier: LibraryRecord]
    /// Series with a regular-season episode seen, which the Watchlist billboard leaves to Continue Watching.
    let startedSeries: Set<MediaIdentifier>
    /// Series with any episode mark, as `EpisodeProgressStore.isStarted` answers: a poster marks them as being
    /// watched (`PosterStandingBadge`).
    let markedSeries: Set<MediaIdentifier>
    /// The Watchlist's billboard, saved rows and Watched grid, ready to draw.
    let watchlist: WatchlistPresentation
    var records: [LibraryRecord] { collections.watched }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.records == rhs.records && lhs.collections.episodeHistory == rhs.collections.episodeHistory
            && lhs.startedSeries == rhs.startedSeries && lhs.markedSeries == rhs.markedSeries
            && lhs.watchlist == rhs.watchlist
    }
}

/// One title's share of a per-title value — its standing, its Continue Watching entry, its ratings — observed on its
/// own, so a change to another title redraws nothing that reads it. The owner assigns only a changed value.
@MainActor
@Observable
final class ProjectedCell<Value: Equatable> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// Watched history, the Watchlist's Watched collection and Continue Watching, worked out off the main thread from
/// the episode store and the library, and kept up to date one series at a time.
///
/// Screens used to build these in `body` and on every appearance, from the whole episode store: 384 ms to open the
/// Watchlist at 500 series and 8,000 watched episodes, 66 ms of Continue Watching at launch, and — because the
/// Watchlist stays mounted under the player and read the store in `body` — the same work again on every progress
/// save while something played. Now the main actor only copies the store's collections (copy-on-write, so no work)
/// and draws the finished result; `WatchedProjector` does the rest, and redoes only the series whose rows changed.
@MainActor
@Observable
final class WatchedProjection {
    /// The Watched collection as last projected; nil until the first projection has landed. Replaced only when
    /// what it shows changed, so a progress save mid-episode redraws nothing that reads it.
    private(set) var watched: WatchedSnapshot?
    /// Continue Watching as last projected, for a screen to draw at once while it asks for a fresh one. Not
    /// observed: it moves on every progress save, and nothing should redraw for that.
    @ObservationIgnored private var continuing: [ContinueItem] = []
    /// Moves only when the finished Continue Watching row changes. A mounted Watchlist follows this outside
    /// `body`, through `LibraryRevisionGate`, so progress does not invalidate every part of that large screen.
    private(set) var continueRevision = 0
    /// Moves only when the finished Continue Watching projection changes. External projections use it as a cheap
    /// unchanged-input key, avoiding a rebuild and policy fanout on quiet background polls.
    @ObservationIgnored private(set) var topShelfRevision = 0
    /// The series off the row, watched up to their newest episode, and those taken off it since last watched, as last
    /// projected: what following a series rests on beside the row itself (`AppModel.followCandidates`).
    @ObservationIgnored private(set) var caughtUpSeries: Set<MediaIdentifier> = []
    @ObservationIgnored private(set) var caughtUpItems: [MediaIdentifier: MediaItem] = [:]
    @ObservationIgnored private(set) var dismissedSeries: Set<MediaIdentifier> = []
    /// Every title's poster standing as last projected, and the cells badges observe, made as badges ask.
    @ObservationIgnored private var standings: [MediaIdentifier: TitleStanding] = [:]
    @ObservationIgnored private var standingCells: [MediaIdentifier: ProjectedCell<TitleStanding?>] = [:]
    /// The cells title pages observe for their series' row entry, made as pages ask.
    @ObservationIgnored private var continueCells: [MediaIdentifier: ProjectedCell<EpisodeProgressStore.Entry?>] = [:]
    /// What results dropped for arriving after a newer one changed (`update`).
    @ObservationIgnored private var missedStandings: Set<MediaIdentifier> = []
    @ObservationIgnored private var missedWatched = false
    @ObservationIgnored private let episodes: EpisodeProgressStore
    @ObservationIgnored private let library: LibraryModel
    @ObservationIgnored private let projector = WatchedProjector()
    @ObservationIgnored private var following = false
    @ObservationIgnored private var armed = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var changedWhilePending = false
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var applied = 0
    /// Number of distinct presentation revisions whose permission delta was captured. Retaining
    /// `LibraryModel.lastPresentationChange` must not make later content-only updates rescan every known title.
    @ObservationIgnored private(set) var presentationAuthorityCaptures = 0
    /// Permission questions asked while capturing authority. Content-only arrivals add only their previously unseen
    /// ids; tests use this to keep the incremental path from drifting back to an all-title policy pass.
    @ObservationIgnored private(set) var presentationPermissionEvaluations = 0
    @ObservationIgnored private(set) var titleReprojections = 0
    @ObservationIgnored private var capturedPresentationRevision: Int?
    @ObservationIgnored private var capturedEpisodeRevision: Int?
    @ObservationIgnored private var capturedContentRevision: Int?
    @ObservationIgnored private var observedPresentationIDs: Set<MediaIdentifier> = []
    @ObservationIgnored private var pendingPresentationPermissions: [MediaIdentifier: Bool] = [:]
    @ObservationIgnored private var presentationPermissionGeneration = 0
    /// den-atlas's dates for the followed series (`AppModel.followedAiring`), for a caught-up series due soon.
    @ObservationIgnored var airing: [TMDBID: SeriesAiring] = [:] { didSet { if following, airing != oldValue { refresh() } } }

    init(episodes: EpisodeProgressStore, library: LibraryModel) {
        self.episodes = episodes
        self.library = library
    }

    /// Follow the store and the library from now on, so `watched` keeps up. Idempotent.
    func start() {
        guard !following else { return }
        following = true
        refresh()
    }

    /// Continue Watching as of now, newest first; `mediaType` keeps one kind (the Movies and Series tabs).
    func continueItems(mediaType: MediaType? = nil) async -> [ContinueItem] {
        start()
        await update()
        return lastContinueItems(mediaType: mediaType)
    }

    /// A title's poster standing as last projected. Reading it observes this title alone: a library change redraws
    /// only the badges of the titles it changed.
    func standing(_ id: MediaIdentifier) -> TitleStanding? {
        if let cell = standingCells[id] { return cell.value }
        let cell = ProjectedCell(standings[id])
        standingCells[id] = cell
        return cell.value
    }

    /// The series' entry on the Continue Watching row as last projected, or nil; reading it observes this series alone.
    /// The title page and a remote play act on it, not on a policy question of their own, so they offer the row's episode
    /// — never one not out yet (`upcoming`).
    func continueEntry(_ id: MediaIdentifier) -> EpisodeProgressStore.Entry? {
        rowEntry(id).flatMap { $0.upcoming == nil ? $0 : nil }
    }

    /// The series' entry on the row as it is drawn, including one waiting for an episode not out yet (`upcoming`).
    /// Observes this series alone, as `continueEntry` does.
    func rowEntry(_ id: MediaIdentifier) -> EpisodeProgressStore.Entry? {
        if let cell = continueCells[id] { return cell.value }
        let cell = ProjectedCell(Self.entry(id, in: continuing))
        continueCells[id] = cell
        return cell.value
    }

    private static func entry(_ id: MediaIdentifier, in items: [ContinueItem]) -> EpisodeProgressStore.Entry? {
        for case .episode(let entry) in items where entry.id == id { return entry }
        return nil
    }

    /// Continue Watching as last projected — at once, with no work — or empty before the first projection.
    /// One kind is the whole row filtered: a series' entry and a film's record never share an id, and filtering
    /// keeps the row's order, so this is the row `ContinueItem.list(mediaType:)` builds.
    func lastContinueItems(mediaType: MediaType? = nil) -> [ContinueItem] {
        guard let mediaType else { return continuing }
        return continuing.filter { $0.id.mediaType == mediaType }
    }

    /// The series Continue Watching cannot name yet, with their nameless marks' keys
    /// (`EpisodeProgressStore.hydrateMissingContinueDisplay`), worked out off the main thread.
    func seriesNeedingDisplay() async -> [MediaIdentifier: Set<String>] {
        start()
        await update()
        return await projector.seriesNeedingDisplay()
    }

    /// The started series whose season layout should be fetched (`EpisodeProgressStore.needsLayout`), worked out
    /// off the main thread.
    func seriesNeedingLayout() async -> [MediaIdentifier] {
        start()
        await update()
        return await projector.seriesNeedingLayout(now: episodes.now())
    }

    /// Why each started series is, or is not, on the row: `EpisodeProgressStore.continueWatchingReport`, from the
    /// projection's own answers.
    func continueWatchingReport(limit: Int = 60) async -> String {
        start()
        await update()
        return await projector.report(limit: limit)
    }

    /// Bring the projection up to date once whatever is running has finished; changes meanwhile coalesce into one.
    private func refresh() {
        guard pending == nil else {
            changedWhilePending = true
            return
        }
        pending = Task { [weak self] in
            guard let self else { return }
            repeat {
                changedWhilePending = false
                await update()
            } while changedWhilePending
            pending = nil
        }
    }

    private func update() async {
        await episodes.ready()
        follow()
        sequence += 1
        capturePresentationPermissions()
        let input = WatchedProjector.Input(
            episodes: episodes, library: library, airing: airing, sequence: sequence,
            presentationPermissions: pendingPresentationPermissions,
            presentationPermissionGeneration: presentationPermissionGeneration
        )
        guard let result = await projector.update(input) else { return }
        titleReprojections += result.reprojectedTitles.count
        acknowledgePresentationPermissions(result.presentationPermissionGeneration)
        // Results can come back in another order than they were asked for; only a newer one is shown. Each result
        // reports what changed since the one before it, so what a dropped one changed is applied with the next.
        guard input.sequence > applied else {
            missedStandings.formUnion(result.standingsChanged)
            if result.watched != nil { missedWatched = true }
            return
        }
        applied = input.sequence
        if continuing != result.continuing {
            continuing = result.continuing
            continueRevision &+= 1
            topShelfRevision &+= 1
        }
        caughtUpSeries = result.caughtUp
        caughtUpItems = result.caughtUpItems
        dismissedSeries = result.dismissed
        // Looked up by id once: every series poster on screen holds a cell (`AppModel.availabilityEpisode`).
        var entries: [MediaIdentifier: EpisodeProgressStore.Entry] = [:]
        for case .episode(let entry) in continuing where entries[entry.id] == nil { entries[entry.id] = entry }
        for (id, cell) in continueCells where cell.value != entries[id] { cell.value = entries[id] }
        let standingsChanged = result.standingsChanged.union(missedStandings)
        missedStandings = []
        if !standingsChanged.isEmpty {
            standings = result.standings
            for id in standingsChanged {
                if let cell = standingCells[id], cell.value != standings[id] { cell.value = standings[id] }
            }
        }
        if let changed = result.watched ?? (missedWatched ? result.current : nil) { watched = changed }
        missedWatched = false
    }

    private func acknowledgePresentationPermissions(_ generation: Int) {
        guard generation == presentationPermissionGeneration else { return }
        pendingPresentationPermissions.removeAll(keepingCapacity: true)
    }

    private func capturePresentationPermissions() {
        let revision = library.presentationRevision
        let authorityChanged = capturedPresentationRevision != revision
        let contentChanged = capturedEpisodeRevision != episodes.ledgerRevision
            || capturedContentRevision != library.contentRevision
        var permissionIDs: Set<MediaIdentifier> = []
        if contentChanged {
            let observed = WatchedProjector.Input.presentationIdentifiers(episodes: episodes, library: library)
            permissionIDs.formUnion(observed.subtracting(observedPresentationIDs))
            observedPresentationIDs.formUnion(observed)
            capturedEpisodeRevision = episodes.ledgerRevision
            capturedContentRevision = library.contentRevision
        }
        if authorityChanged {
            capturedPresentationRevision = revision
            presentationAuthorityCaptures &+= 1
            if sequence == 1 || library.lastPresentationChange?.policyChanged == true {
                permissionIDs.formUnion(observedPresentationIDs)
            } else {
                permissionIDs.formUnion(library.lastPresentationChange?.changedTitles ?? [])
            }
        }
        guard !permissionIDs.isEmpty else { return }
        presentationPermissionEvaluations += permissionIDs.count
        for id in permissionIDs { pendingPresentationPermissions[id] = library.permitsPresentation(id) }
        presentationPermissionGeneration &+= 1
    }

    /// Re-arm the observation of what the projection reads, before reading it, so no change goes unseen.
    private func follow() {
        guard following, !armed else { return }
        armed = true
        withObservationTracking {
            _ = episodes.saved
            _ = library.contentRevision
            _ = library.presentationRevision
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.armed = false
                self?.refresh()
            }
        }
    }
}

/// The projection's worker: holds each series' rows, its seen episodes (`WatchedIndex`) and its Continue Watching
/// outcome, and on each update redoes only the series whose rows, layout, dismissal or library record changed.
actor WatchedProjector {
    typealias Store = EpisodeProgressStore

    /// What the projection reads, copied on the main actor. Every collection is copy-on-write, so the copy is free,
    /// and a collection that did not change is compared by identity and skipped.
    struct Input: Sendable {
        var sequence = 0
        var marks: [String: Store.Mark] = [:]
        var watchedKeys: Set<String> = []
        var canonical: [String: EpisodeRow] = [:]
        /// Per series, the episode keys above and a count that moves whenever they may differ (`EpisodeMirror`).
        var names: [MediaIdentifier: Set<String>] = [:]
        var rebuilt: [MediaIdentifier: Int] = [:]
        var unwatched: [String: Date] = [:]
        var shapes: [String: Store.SeriesShape] = [:]
        var dismissed: [String: Date] = [:]
        var watchlist: [LibraryRecord] = []
        var continueWatching: [LibraryRecord] = []
        var watched: [LibraryRecord] = []
        /// The library's records unfiltered, as `LibraryModel.record` reads them.
        var records: [MediaIdentifier: LibraryRecord] = [:]
        /// When the followed series' episodes come out, as of the viewer's day (`ContinueWatching.Schedule`).
        var schedules: [MediaIdentifier: ContinueWatching.Schedule] = [:]
        /// Only changed exact-title permissions, except the first/policy-wide pass which supplies every known id.
        var presentationPermissions: [MediaIdentifier: Bool] = [:]
        /// Monotonic token for the permission delta. Newly observed content can advance it while the underlying
        /// authority revision stays fixed; the worker consumes each accumulated delta once.
        var presentationPermissionGeneration = -1
    }

    /// One series' share of the store, under the keys the store holds them by.
    private struct Rows {
        var marks: [String: Store.Mark] = [:]
        var flags: [String: EpisodeCoord] = [:]
        var canonical: [String: EpisodeRow] = [:]
        var isEmpty: Bool { marks.isEmpty && flags.isEmpty && canonical.isEmpty }
    }

    private var last = Input()
    private var rows: [MediaIdentifier: Rows] = [:]
    private var index = WatchedIndex()
    private var displays: [MediaIdentifier: MediaItem] = [:]
    private var started: Set<MediaIdentifier> = []
    private var marked: Set<MediaIdentifier> = []
    private var states: [MediaIdentifier: Store.ContinueState] = [:]
    private var outcomes: [MediaIdentifier: Store.ContinueOutcome] = [:]
    /// den-core's last answer per series, beside the input it answered.
    private var decisions: [MediaIdentifier: (input: ContinueWatching.Input, decision: ContinueDecision)] = [:]
    /// A refusal is not a decision. Reproject it on the next owned update even when its policy input is unchanged.
    private var refusedDecisions: Set<MediaIdentifier> = []
    private var continuing: [ContinueItem] = []
    private var watched: WatchedSnapshot?
    private var standings: [MediaIdentifier: TitleStanding] = [:]
    private var presentationAllowed: [MediaIdentifier: Bool] = [:]

    /// One update's result: the Watched snapshot when it changed (nil when it did not) and as it now is, the whole
    /// Continue Watching row, and every title's poster standing with the titles whose standing changed.
    struct Update: Sendable {
        let watched: WatchedSnapshot?
        let current: WatchedSnapshot?
        let continuing: [ContinueItem]
        let standings: [MediaIdentifier: TitleStanding]
        let standingsChanged: Set<MediaIdentifier>
        let reprojectedTitles: Set<MediaIdentifier>
        let presentationPermissionGeneration: Int
        /// The series off the row because they are watched up to their newest episode (`isCaughtUpDrop`).
        let caughtUp: Set<MediaIdentifier>
        /// Those series as the episode store names them, for one with no title record in the library.
        let caughtUpItems: [MediaIdentifier: MediaItem]
        /// The series taken off the row since last watched, as den-core weighs `dismissed_at` against the latest mark.
        let dismissed: Set<MediaIdentifier>
    }

    /// Bring the projection up to `input`; nil when `input` is older than one already applied.
    func update(_ input: Input) -> Update? {
        guard input.sequence > last.sequence else { return nil }
        var changed = takeRows(input)
        changed.formUnion(refusedDecisions)
        changed.formUnion(takePresentationPermissions(input))
        let shapesChanged = Self.changedKeys(last.shapes, input.shapes)
        for keys in [Self.changedKeys(last.unwatched, input.unwatched), Self.changedKeys(last.dismissed, input.dismissed),
                     shapesChanged] {
            changed.formUnion(keys.compactMap(Store.episodeSeriesID))
        }
        Self.diff(last.records, input.records) { id, _, _ in changed.insert(id) }
        Self.diff(last.schedules, input.schedules) { id, _, _ in if rows[id] != nil { changed.insert(id) } }
        var historyChanged = watched == nil || !shapesChanged.isEmpty
            || last.watchlist != input.watchlist || last.continueWatching != input.continueWatching
            || last.watched != input.watched
        for id in changed where reproject(id, input) { historyChanged = true }
        if !changed.isEmpty || last.continueWatching != input.continueWatching { assembleRow(input) }
        // A standing reads the title's record and whether it has a mark, so it can only move for a changed title.
        var standingsChanged = Set<MediaIdentifier>()
        for id in changed {
            let standing = TitleStanding.of(input.records[id], started: id.mediaType == .tv && marked.contains(id))
            guard standings[id] != standing else { continue }
            standings[id] = standing
            standingsChanged.insert(id)
        }
        last = input
        var published: WatchedSnapshot?
        if historyChanged {
            let next = snapshot(input)
            if next != watched {
                watched = next
                published = next
            }
        }
        let caughtUp = Set(decisions.compactMap { id, known in
            outcomes[id] != nil && known.decision.isCaughtUpDrop ? id : nil
        })
        let dismissed = Set(input.dismissed.compactMap { key, at -> MediaIdentifier? in
            guard let id = Store.episodeSeriesID(key), id.mediaType == .tv else { return nil }
            return at >= (states[id]?.mark?.updatedAt ?? .distantPast) ? id : nil
        })
        return Update(watched: published, current: watched, continuing: continuing, standings: standings,
                      standingsChanged: standingsChanged, reprojectedTitles: changed,
                      presentationPermissionGeneration: input.presentationPermissionGeneration,
                      caughtUp: caughtUp, caughtUpItems: displays.filter { caughtUp.contains($0.key) },
                      dismissed: dismissed)
    }

    /// The row from every candidate the row can place, not only the changed ones: each is kept from its own last change,
    /// so a write asks den-core about one series and the row is ordered from the answers kept.
    private func assembleRow(_ input: Input) {
        let series = outcomes.values.compactMap { $0.candidate.flatMap { $0.row.mayBeOnRow ? $0 : nil } }
        continuing = ContinueItem.assemble(series: series, movies: input.continueWatching,
                                           dismissedAt: { input.dismissed[EpisodeMirror.titleKey($0)] })
    }

    private func takePresentationPermissions(_ input: Input) -> Set<MediaIdentifier> {
        guard input.presentationPermissionGeneration != last.presentationPermissionGeneration else { return [] }
        var changed: Set<MediaIdentifier> = []
        for (id, allowed) in input.presentationPermissions where presentationAllowed[id] != allowed {
            presentationAllowed[id] = allowed
            changed.insert(id)
        }
        return changed
    }

    func report(limit: Int) -> String {
        Store.continueWatchingReport(outcomes.map { (EpisodeMirror.titleKey($0.key), $0.value) },
                                     shown: Set(continuing.map(\.id)), decisions: decisions.mapValues(\.decision),
                                     limit: limit)
    }

    /// The started series `EpisodeProgressStore.needsLayout` would fetch a season layout for, as of `now`.
    func seriesNeedingLayout(now: Date) -> [MediaIdentifier] {
        states.compactMap { id, state in
            presentationAllowed[id] != false && id.mediaType == .tv
                && Store.needsLayout(shape: last.shapes[EpisodeMirror.titleKey(id)], state: state, now: now) ? id : nil
        }
    }

    /// As `EpisodeProgressStore.hydrateMissingContinueDisplay` finds them: each series' marks with no title, and a
    /// series with a watched flag of no mark of its own whose layout carries no title either.
    func seriesNeedingDisplay() -> [MediaIdentifier: Set<String>] {
        var names: [MediaIdentifier: Set<String>] = [:]
        for (id, series) in rows where presentationAllowed[id] != false {
            let nameless = Set(series.marks.filter { $0.value.title.isEmpty }.keys)
            if !nameless.isEmpty {
                names[id] = nameless
            } else if series.flags.keys.contains(where: { series.marks[$0] == nil }),
                      last.shapes[EpisodeMirror.titleKey(id)]?.title?.isEmpty ?? true {
                names[id] = []
            }
        }
        return names
    }

    /// Rebuild the `Rows` of each series the store rebuilt since the last update — found by its per-series count, not
    /// by comparing every row — from that series' own keys. Returns the series touched.
    private func takeRows(_ input: Input) -> Set<MediaIdentifier> {
        var changed = Set<MediaIdentifier>()
        Self.diff(last.rebuilt, input.rebuilt) { id, _, _ in changed.insert(id) }
        for id in changed {
            var series = Rows()
            for name in input.names[id] ?? [] {
                series.marks[name] = input.marks[name]
                if input.watchedKeys.contains(name) { series.flags[name] = Store.coordinate(name) }
                series.canonical[name] = input.canonical[name]
            }
            rows[id] = series.isEmpty ? nil : series
        }
        return changed
    }

    /// Redo one series from its rows: what it has seen, how it is named, whether it has started, and its place on
    /// Continue Watching. Returns whether the Watched history may have changed.
    private func reproject(_ id: MediaIdentifier, _ input: Input) -> Bool {
        let series = rows[id] ?? Rows()
        if series.isEmpty { rows[id] = nil }
        let key = EpisodeMirror.titleKey(id)
        guard presentationAllowed[id] != false else {
            let historyChanged = index.replace(id, seen: [:])
            displays[id] = nil
            _ = Self.toggle(id, in: &started, to: false)
            _ = Self.toggle(id, in: &marked, to: false)
            outcomes[id] = nil
            states[id] = nil
            decisions[id] = nil
            refusedDecisions.remove(id)
            return historyChanged
        }
        var historyChanged = index.replace(id, seen: Self.seen(series, seriesUnwatched: input.unwatched[key]))
        let display = Store.display(for: id, mark: series.marks.values.first, shape: input.shapes[key])
        if displays[id] != display {
            displays[id] = display
            historyChanged = true
        }
        // As `episodeTally(series:)` counts for the billboard: a watched bit or a finished mark, never a Special.
        let isStarted = series.flags.values.contains { $0.season != 0 }
            || series.marks.values.contains { $0.fraction >= LibraryRecord.watchedThreshold && $0.season != 0 }
        if Self.toggle(id, in: &started, to: isStarted) { historyChanged = true }
        if Self.toggle(id, in: &marked, to: !series.marks.isEmpty) { historyChanged = true }
        guard !series.marks.isEmpty || !series.flags.isEmpty else {
            outcomes[id] = nil
            states[id] = nil
            decisions[id] = nil
            refusedDecisions.remove(id)
            return historyChanged
        }
        var state = Store.ContinueState()
        for mark in series.marks.values { state.note(mark) }
        for (flagKey, coord) in series.flags where series.marks[flagKey] == nil { state.note(flag: coord) }
        states[id] = state
        let record = input.records[id]
        // The row places the series by this answer (`ContinueWatching.row`); following it (`caughtUp`) and the report
        // read it too.
        outcomes[id] = Store.outcome(id: id, state: state, shape: input.shapes[key], dismissedAt: input.dismissed[key],
                                     schedule: input.schedules[id], titleWatched: record?.status.value == .watched,
                                     named: { record?.displayItem }, record: record, decide: { decision(id, $0) })
        return historyChanged
    }

    private func decision(_ id: MediaIdentifier, _ input: ContinueWatching.Input) -> ContinueDecision {
        if let known = decisions[id], ContinueWatching.stillAnswers(known.decision, asked: known.input, for: input) {
            return known.decision
        }
        switch ContinueWatching.answer(input) {
        case .success(let decision):
            decisions[id] = (input, decision)
            refusedDecisions.remove(id)
            return decision
        case .refused:
            refusedDecisions.insert(id)
            return decisions[id]?.decision
                ?? .none(code: "refused", reason: "the policy could not answer")
        }
    }

    private func snapshot(_ input: Input) -> WatchedSnapshot {
        let records = input.watchlist + input.continueWatching + input.watched
        let history = index.entries(
            library: records,
            // Any record names it: a series taken off the watchlist is in none of the three lists, and still watched.
            display: { id in
                self.displays[id] ?? Store.display(for: id, mark: nil, shape: input.shapes[EpisodeMirror.titleKey(id)])
                    ?? input.records[id]?.displayItem
            },
            layout: { id in
                input.shapes[EpisodeMirror.titleKey(id)].map { WatchedIndex.Layout(seasons: $0.seasons, lastAired: $0.lastAired) }
            }
        )
        let collections = EpisodeLibraryCollections(titleWatched: input.watched, episodeHistory: history)
        return WatchedSnapshot(collections: collections,
                               byID: Dictionary(collections.watched.map { ($0.id, $0) },
                                                uniquingKeysWith: { first, _ in first }),
                               startedSeries: started, markedSeries: marked,
                               watchlist: WatchlistPresentation(watchlist: input.watchlist, collections: collections,
                                                                startedSeries: started))
    }

    /// What one series has seen, from the same two sources `EpisodeProgressStore.historyEntries` reads: its watched
    /// flags and its wire rows (every mark is one of those rows). `seriesUnwatched` is the series' reset, looked up once.
    private static func seen(_ series: Rows, seriesUnwatched: Date?) -> [EpisodeCoord: Date?] {
        var seen: [EpisodeCoord: Date?] = [:]
        for coord in series.flags.values { seen.noteSeen(coord, at: nil) }
        for row in series.canonical.values {
            if let episode = Store.seen(canonical: row, unwatchedAt: seriesUnwatched) { seen.noteSeen(episode.coord, at: episode.at) }
        }
        return seen
    }

    /// Put `id` in or out of `set`. Returns whether that changed it.
    private static func toggle(_ id: MediaIdentifier, in set: inout Set<MediaIdentifier>, to member: Bool) -> Bool {
        member ? set.insert(id).inserted : set.remove(id) != nil
    }

    /// Each key whose value differs between the two, with both values. Identical storage is skipped at once.
    private static func diff<Key: Hashable, Value: Equatable>(
        _ old: [Key: Value], _ new: [Key: Value], _ visit: (Key, Value?, Value?) -> Void
    ) {
        guard old != new else { return }
        for (key, value) in new where old[key] != value { visit(key, old[key], value) }
        for (key, value) in old where new[key] == nil { visit(key, value, nil) }
    }

    private static func changedKeys<Value: Equatable>(_ old: [String: Value], _ new: [String: Value]) -> [String] {
        var keys: [String] = []
        diff(old, new) { key, _, _ in keys.append(key) }
        return keys
    }
}

extension WatchedProjector.Input {
    @MainActor
    init(episodes: EpisodeProgressStore, library: LibraryModel, airing: [TMDBID: SeriesAiring] = [:], sequence: Int,
         presentationPermissions capturedPermissions: [MediaIdentifier: Bool]? = nil,
         presentationPermissionGeneration capturedGeneration: Int? = nil) {
        let ledger = episodes.saved
        let permissions = capturedPermissions ?? Self.presentationPermissions(
            episodes: episodes, library: library,
            full: sequence == 1 || library.lastPresentationChange?.policyChanged == true
        )
        self.init(sequence: sequence, marks: ledger.marks, watchedKeys: ledger.watchedKeys,
                  canonical: ledger.canonicalEpisodes, names: ledger.names, rebuilt: ledger.rebuilt,
                  unwatched: ledger.unwatched, shapes: ledger.shapes,
                  dismissed: ledger.dismissed, watchlist: library.watchlist,
                  continueWatching: library.continueWatching, watched: library.watched, records: library.recordsByID,
                  schedules: ContinueWatching.Schedule.of(airing, now: episodes.now()),
                  presentationPermissions: permissions,
                  presentationPermissionGeneration: capturedGeneration ?? sequence)
    }

    @MainActor
    static func presentationPermissions(
        episodes: EpisodeProgressStore, library: LibraryModel, full: Bool
    ) -> [MediaIdentifier: Bool] {
        let permissionIDs: Set<MediaIdentifier>
        if full {
            permissionIDs = presentationIdentifiers(episodes: episodes, library: library)
        } else {
            permissionIDs = library.lastPresentationChange?.changedTitles ?? []
        }
        return Dictionary(uniqueKeysWithValues: permissionIDs.map {
            ($0, library.permitsPresentation($0))
        })
    }

    @MainActor
    static func presentationIdentifiers(
        episodes: EpisodeProgressStore, library: LibraryModel
    ) -> Set<MediaIdentifier> {
        let ledger = episodes.saved
        var ids = Set(library.recordsByID.keys)
        ids.formUnion(ledger.marks.values.compactMap { mark in
            MediaType(rawValue: mark.type).map { MediaIdentifier(mark.id, $0) }
        })
        ids.formUnion(ledger.watchedKeys.compactMap { EpisodeProgressStore.episodeSeriesID($0) })
        ids.formUnion(ledger.canonicalEpisodes.values.map {
            MediaIdentifier($0.title.id, $0.title.type)
        })
        return ids
    }
}
