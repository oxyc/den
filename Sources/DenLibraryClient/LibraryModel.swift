import DenKit
import Foundation
import Observation
// swiftlint:disable file_length

/// Apple-client library state (M4-05) over the `LibraryStore` seam. Applies the
/// `LibraryStateMachine` + `LibraryReconciler` on every mutation and re-publishes.
@MainActor
@Observable
// swiftlint:disable:next type_body_length
public final class LibraryModel {
    /// A synchronous capability for one title under the exact presentation projection that issued it. Retained
    /// views carry this small value into actions so a same-profile policy replacement can retire the action before
    /// any store await, without copying the approval set or re-running metadata policy on every render.
    public struct PresentationLease: Sendable, Equatable {
        fileprivate let identifier: MediaIdentifier
        fileprivate let policyRevision: Int
        fileprivate let titleRevision: Int
    }

    public struct PresentationChange: Sendable, Equatable {
        public let policyChanged: Bool
        public let changedTitles: Set<MediaIdentifier>
        public let revokedTitles: Set<MediaIdentifier>

        public var changed: Bool { policyChanged || !changedTitles.isEmpty }
        public var restoredTitles: Set<MediaIdentifier> { changedTitles.subtracting(revokedTitles) }
    }

    /// Shared with the record log (`LibraryLogSync`), which reconciles remote rows into it.
    public let store: any LibraryStore
    /// Called after a user action changes the library, so it goes out to the record log.
    @ObservationIgnored public var onChange: (() -> Void)?
    /// Called ONLY for locally originated library mutations (`save`, `remove`, `watched`, `unwatched`);
    /// remote synced rows and tracker pulls never fire this callback.
    @ObservationIgnored public var onLocalLibraryActivity: (@MainActor ([PendingPush]) -> Void)?
    private let now: @Sendable () -> Date
    /// Connected watch-trackers (SIMKL). Set by `AppModel`; nil in tests/preview. User actions push
    /// here (P3, movies only — episodes scrobble from the player); `syncFromTrackers` pulls + reconciles
    /// (P4). **Pulls apply to the store directly, never through the pushing methods** — the echo guard, so
    /// a pulled mark can't loop back out to the trackers.
    @ObservationIgnored public var watchSync: WatchSync?
    /// What each tracker last reported, so a pull can tell a removal from a quiet fetch (P6).
    @ObservationIgnored public var snapshotStore: (any TrackerListSnapshotStore)?
    /// Durable local→tracker write queue (TRACK-01 P3). User actions enqueue here; a failed push is retained
    /// and retried on the next drain rather than lost.
    @ObservationIgnored public var pushOutbox: PushOutbox?
    /// Resolve a bare tmdb id to its poster-card display (title/poster/year). Set by `AppModel` to a TMDB
    /// lookup; nil in tests/preview. A tracker or companion pull can store a record from an id alone
    /// (P4 / COMP-07), and without display it would render as a nameless placeholder — `refresh()` uses
    /// this to hydrate such records, self-healing existing ones and any future bare write.
    @ObservationIgnored public var resolveDisplay: (@Sendable (MediaIdentifier) async -> MediaItem?)?
    /// Ask the presentation gate alone to admit a title, with no display lookup: true when it admitted it. A record
    /// whose display is already complete is hydrated only for that admission, so it is asked here rather than fetched
    /// again. nil falls back to `resolveDisplay`.
    @ObservationIgnored public var authorizeDisplay: (@Sendable (MediaIdentifier) async -> Bool)?
    /// Ids we've already tried to hydrate this session — don't re-fetch a record that resolved (it now has a
    /// poster) or one that failed (avoid hammering TMDB); a relaunch retries the failures.
    @ObservationIgnored private var hydratingDisplay: Set<MediaIdentifier> = []
    /// A fixed-key runtime deactivates its model with the same generation fence as its transport. Standalone models
    /// remain active for their entire lifetime unless a runtime explicitly takes ownership of this seam.
    @ObservationIgnored private var runtimeActive = true
    /// Cached-authority launch may read this model before the network confirms it, but it may not mutate its store.
    @ObservationIgnored private var runtimeWritable = true
    @ObservationIgnored private var runtimeGeneration: UInt64 = 0
    @ObservationIgnored private let runtimeWriteFence = LibraryRuntimeWriteFence()
    /// Fire-and-forget display lookups are owned so profile switches can cancel them instead of relying only on the
    /// lookup implementation to notice caller cancellation.
    @ObservationIgnored private var displayHydrationTasks: [UUID: Task<Void, Never>] = [:]
    /// Store writes are likewise owned. Production stores perform their write atomically once actor-entered; owning
    /// the awaiting task closes the cancellable boundary for adapters that suspend before accepting that write.
    @ObservationIgnored private var runtimeWriteTasks: [UUID: Task<Void, any Error>] = [:]
    /// Desired Watchlist edits for one title are linearized across their read/commit boundary. The store transaction
    /// is atomic, but two callers could otherwise both read the same old row and journal the same desired state.
    @ObservationIgnored private var watchlistMutations: [MediaIdentifier: (UUID, Task<Bool, Never>)] = [:]
    /// Supplied by the client shell so shared state does not own an app-global preferences domain.
    @ObservationIgnored private let deviceIdentity: LibraryDeviceIdentityProvider

    public private(set) var watchlist: [LibraryRecord] = []
    public private(set) var continueWatching: [LibraryRecord] = []
    /// Titles marked watched (V2-39), most-recently-watched first.
    public private(set) var watched: [LibraryRecord] = []
    /// Changes whenever a completed refresh publishes different library content. Screens that copy owned rows
    /// into their own models observe this so background tracker/log syncs appear without a tab round trip.
    public private(set) var contentRevision = 0
    /// Changes only when the underlying searchable records change. Presentation-only approval edits keep this
    /// stable so Search can synchronously remove revoked cards without rebuilding its local all-title query.
    public private(set) var searchableContentRevision = 0
    /// Changes only when the authenticated presentation authority or exact approval set changes. External surfaces
    /// use this to revoke an already-published restricted projection before rebuilding it under the new scope.
    public private(set) var presentationRevision = 0
    /// Changes only for profile/policy replacement. Approval-only edits use per-title revisions so unrelated
    /// retained content and requests stay warm.
    public private(set) var presentationPolicyRevision = 0
    /// Changes only when an unchanged policy gains one or more exact approvals. Search uses this narrow signal to
    /// restore matching local rows; pure revocations synchronously filter and do not rebuild an all-title index.
    public private(set) var presentationRestoreRevision = 0
    /// Exact delta most recently published. Retained clients use this to touch only affected title membership.
    public private(set) var lastPresentationChange: PresentationChange?
    /// Atlas taste input, computed off-main once per library publication. Display-only hydration leaves it alone.
    public private(set) var tasteFingerprint = 0
    /// Set when a write fails (UX-06) — the UI surfaces it instead of silently dropping the action.
    public private(set) var lastError: String?
    /// Raw lookup storage. Whole-library presentation APIs observe `byIDRevision`; the per-title cell initializer
    /// deliberately reads this ignored storage so its first render does not retain one broad dictionary dependency.
    @ObservationIgnored private var byID: [MediaIdentifier: LibraryRecord] = [:]
    private var byIDRevision = 0
    /// One cell per live view that asks for exact-title observation. Views retire their token on disappearance, so
    /// publication work follows the mounted viewport/detail pages rather than every title browsed this session.
    @ObservationIgnored private var titleCells: [UUID: LibraryTitleCell] = [:]
    @ObservationIgnored private(set) var lastTitleCellScanCount = 0
    /// Presentation-only authority. The raw store remains intact for convergence and mutations, while restricted
    /// profiles cannot render rich fields until an exact approval or fresh policy evidence admits the title.
    @ObservationIgnored private var presentationScope: PairedTitleMetadataResolver.Scope?
    /// The exact approvals from the last authenticated control projection. `presentationAllowed` can additionally
    /// contain titles admitted by fresh maturity evidence; comparing the next control pass with this base keeps an
    /// identical authority from discarding those still-valid admissions and triggering redundant reloads.
    @ObservationIgnored private var presentationApproved: Set<MediaIdentifier>?
    @ObservationIgnored private var presentationAdmitted: Set<MediaIdentifier> = []
    @ObservationIgnored private var presentationAllowed: Set<MediaIdentifier>?
    @ObservationIgnored private var presentationTitleRevisions: [MediaIdentifier: Int] = [:]
    /// The active records as the store last listed them (its `allActive()` order), which `byID` and the three
    /// collections were built from.
    @ObservationIgnored private var activeOrder: [LibraryRecord] = []
    @ObservationIgnored private var activeSearchableItems: [MediaItem] = []
    /// The records display hydration would fetch a title for, worked out with the collections.
    @ObservationIgnored private var needingDisplay: [LibraryRecord] = []
    /// The store revision the published collections were read at; nil makes the next refresh read the store.
    @ObservationIgnored private var appliedRevision: Int?
    /// Each read is numbered when it is asked for; an older one never replaces a newer one's collections.
    @ObservationIgnored private var readSequence = 0
    @ObservationIgnored private var appliedSequence = 0
    /// Reads (and patches) whose collections are being built and not yet applied.
    @ObservationIgnored private var readsInFlight = 0
    /// Moves whenever what a build compares against changes, so a build overtaken by it is redone.
    @ObservationIgnored private var publishedVersion = 0
    /// How many times the collections were built, for tests that check a refresh did no work.
    @ObservationIgnored private(set) var collectionBuilds = 0
    /// Active records reprojected by exact approval/admission changes. This excludes array storage shifts and records
    /// touched by full policy-scope builds; tests use it to prove one membership edit does not re-evaluate the library.
    @ObservationIgnored private(set) var selectiveProjectionRecords = 0
    @ObservationIgnored private var activeOrderPositions: [MediaIdentifier: Int] = [:]

    public init(store: any LibraryStore, now: @escaping @Sendable () -> Date = { Date() },
                deviceIdentity: @escaping LibraryDeviceIdentityProvider = {
                    LibraryDeviceIdentity.resolution(in: .standard)
                }) {
        self.store = store
        self.now = now
        self.deviceIdentity = deviceIdentity
    }

    public func refresh(waitForDisplay: Bool = false) async {
        await refresh(waitForDisplay: waitForDisplay, expectedGeneration: runtimeGeneration)
    }

    @discardableResult
    public func authorizePresentation(
        _ authorization: PairedTitleMetadataResolver.PresentationAuthorization,
        willChange: (() -> Void)? = nil
    ) -> PresentationChange {
        let policyChanged = presentationScope != authorization.scope
        let priorApproved = presentationApproved ?? []
        let nextApproved = authorization.approved ?? []
        let changedTitles = authorization.approved == nil || presentationApproved == nil
            ? Set<MediaIdentifier>() : priorApproved.symmetricDifference(nextApproved)
        let revokedTitles = changedTitles.intersection(priorApproved)
        let restoredTitles = changedTitles.intersection(nextApproved)
        let change = PresentationChange(
            policyChanged: policyChanged, changedTitles: changedTitles, revokedTitles: revokedTitles
        )
        if change.changed { willChange?() }
        if policyChanged {
            // A same-profile policy/approval change can arrive while a store actor is awaiting its turn. Revoke
            // that generation at the store's synchronous commit gate, not only at the caller's next resume.
            // An unchanged control pass keeps the generation, including refreshes of transient display admissions.
            runtimeGeneration = runtimeWriteFence.invalidate()
            for task in displayHydrationTasks.values { task.cancel() }
            displayHydrationTasks.removeAll()
            hydratingDisplay.removeAll()
            for task in runtimeWriteTasks.values { task.cancel() }
            runtimeWriteTasks.removeAll()
            presentationPolicyRevision &+= 1
            presentationTitleRevisions.removeAll()
            presentationAdmitted.removeAll()
        } else {
            runtimeWriteFence.invalidate(changedTitles)
            for id in changedTitles {
                presentationTitleRevisions[id, default: 0] &+= 1
                presentationAdmitted.remove(id)
            }
            if !restoredTitles.isEmpty { presentationRestoreRevision &+= 1 }
        }
        presentationScope = authorization.scope
        presentationApproved = authorization.approved
        if authorization.approved == nil {
            presentationAllowed = nil
        } else {
            presentationAllowed = nextApproved.union(presentationAdmitted)
        }
        if change.changed {
            lastPresentationChange = change
            presentationRevision &+= 1
            if policyChanged {
                publish()
            } else {
                publish(changedTitles: changedTitles)
            }
        }
        return change
    }

    /// Exact current display authority for local title search. Raw activity remains intact for convergence;
    /// its retained rich metadata must not let a restricted search rediscover a now-denied title.
    public var searchableItems: [MediaItem] {
        activeSearchableItems.filter { presentationAllowed?.contains($0.identifier) != false }
    }

    /// Raw convergence rows projected through current presentation authority. Personal discovery must never seed
    /// itself from a revoked record merely because the durable activity row remains in the store.
    public var presentedActiveRecords: [LibraryRecord] {
        activeOrder.filter { presentationAllowed?.contains($0.id) != false }
    }

    /// Allocation-free membership check for consumers that only need to know whether the current presentation
    /// contains any active record. Stops at the first permitted row instead of materializing the full projection.
    public var hasPresentedActiveRecords: Bool {
        activeOrder.contains { presentationAllowed?.contains($0.id) != false }
    }

    /// Whether the current authenticated projection may paint or act on this exact title. Unrestricted and local
    /// libraries have no allow-list; a restricted profile must have either an exact approval or fresh policy
    /// evidence admitted during this control pass.
    public func permitsPresentation(_ id: MediaIdentifier) -> Bool {
        presentationAllowed?.contains(id) != false
    }

    public func presentationLease(for id: MediaIdentifier) -> PresentationLease? {
        guard permitsPresentation(id) else { return nil }
        return PresentationLease(
            identifier: id, policyRevision: presentationPolicyRevision,
            titleRevision: presentationTitleRevisions[id, default: 0]
        )
    }

    public func permitsPresentation(_ lease: PresentationLease) -> Bool {
        lease.policyRevision == presentationPolicyRevision
            && lease.titleRevision == presentationTitleRevisions[lease.identifier, default: 0]
            && permitsPresentation(lease.identifier)
    }

    public func permitsPresentation(_ lease: PresentationLease, for id: MediaIdentifier) -> Bool {
        lease.identifier == id && permitsPresentation(lease)
    }

    public func presentationAuthorityRevision(for id: MediaIdentifier) -> String {
        "\(presentationPolicyRevision):\(presentationTitleRevisions[id, default: 0])"
    }

    /// Admit one title only for the currently active scope. This is called after the policy resolver has obtained
    /// fresh Atlas evidence. An identical control pass preserves that evidence; a changed policy or changed exact
    /// membership for this title retires it.
    /// Atomically admit policy evidence only while the title epoch captured before lookup remains current. Scope is
    /// deliberately policy-only, so it cannot by itself fence exact approval removal and restoration.
    @discardableResult
    public func admitPresentation(
        _ id: MediaIdentifier, scope: PairedTitleMetadataResolver.Scope,
        ifCurrent expectedAuthority: String
    ) -> PresentationLease? {
        guard presentationScope == scope,
              presentationAuthorityRevision(for: id) == expectedAuthority else { return nil }
        if presentationAllowed != nil, presentationAllowed?.insert(id).inserted == true {
            presentationAdmitted.insert(id)
            presentationRevision &+= 1
            presentationRestoreRevision &+= 1
            publish(changedTitles: [id])
        }
        return presentationLease(for: id)
    }

    /// Retire only titles admitted by provider evidence under this policy scope. Exact Owner approvals remain
    /// present with their current leases; a later provider generation must obtain fresh evidence for every other
    /// title before it can re-enter the projection.
    @discardableResult
    public func retirePresentationAdmissions(
        scope: PairedTitleMetadataResolver.Scope
    ) -> PresentationChange? {
        guard presentationScope == scope, !presentationAdmitted.isEmpty else { return nil }
        let revoked = presentationAdmitted
        runtimeWriteFence.invalidate(revoked)
        for id in revoked { presentationTitleRevisions[id, default: 0] &+= 1 }
        presentationAdmitted.removeAll()
        presentationAllowed = presentationApproved
        let change = PresentationChange(policyChanged: false, changedTitles: revoked, revokedTitles: revoked)
        lastPresentationChange = change
        presentationRevision &+= 1
        publish(changedTitles: revoked)
        return change
    }

    /// Activating after a profile switch starts a new generation: a suspended read from an older authority cannot
    /// publish merely because this model became active again before it returned.
    /// Opens or retires every durable write admitted by this model. Profile hosts call this synchronously at their
    /// authority boundary so the store's lock-backed commit token and the visible profile generation linearize as
    /// one transition.
    public func setRuntimeActive(_ active: Bool) {
        guard runtimeActive != active else { return }
        runtimeGeneration = runtimeWriteFence.setActive(active)
        runtimeActive = active
        guard !active else { return }
        for task in displayHydrationTasks.values { task.cancel() }
        displayHydrationTasks.removeAll()
        for task in runtimeWriteTasks.values { task.cancel() }
        runtimeWriteTasks.removeAll()
        hydratingDisplay.removeAll()
    }

    func setRuntimeWritable(_ writable: Bool) {
        guard runtimeWritable != writable else { return }
        // Writable authority is part of the same generation as runtime ownership. A write that suspended in a
        // store adapter under the prior authority must fail every post-await commit check even if the runtime
        // remains readable (or is later made writable again).
        runtimeGeneration = runtimeWriteFence.setWritable(writable)
        runtimeWritable = writable
        if !writable {
            for task in runtimeWriteTasks.values { task.cancel() }
            runtimeWriteTasks.removeAll()
        }
    }

    private func refresh(waitForDisplay: Bool, expectedGeneration: UInt64) async {
        guard await load(expectedGeneration: expectedGeneration) else { return }
        if waitForDisplay {
            await hydrateMissingDisplay(needingDisplay, expectedGeneration: expectedGeneration)
        } else {
            scheduleDisplayHydration(needingDisplay, expectedGeneration: expectedGeneration)
        }
    }

    /// One full-library read (AUD-09), and none when the store has not been written since the last: watchlist,
    /// continue-watching and watched are derived from it off the main actor, which only assigns them. Returns
    /// whether the model is still current.
    private func load(expectedGeneration: UInt64) async -> Bool {
        guard isCurrent(expectedGeneration) else { return false }
        readSequence &+= 1
        let sequence = readSequence
        readsInFlight += 1
        defer { readsInFlight -= 1 }
        let read = await store.activeRecords(unlessAt: appliedRevision)   // sorted by addedAt desc
        guard isCurrent(expectedGeneration) else { return false }
        guard let records = read.records else { return true }
        return await apply(records, revision: read.revision, sequence: sequence,
                           expectedGeneration: expectedGeneration)
    }

    /// Build the collections from `records` off the main actor and assign them, unless a newer read got there
    /// first. A build whose baseline moved meanwhile (another read applied, the presentation scope changed) is
    /// redone against the new one. Returns whether the model is still current.
    private func apply(_ records: [LibraryRecord], revision: Int?, sequence: Int,
                       expectedGeneration: UInt64) async -> Bool {
        while sequence > appliedSequence {
            let version = publishedVersion
            collectionBuilds += 1
            let built = await LibraryCollections.build(records, allowed: presentationAllowed, previous: published)
            guard isCurrent(expectedGeneration) else { return false }
            guard version == publishedVersion, sequence > appliedSequence else { continue }
            let next = built.collections
            if built.rawChanged {
                byID = next.byID
                byIDRevision &+= 1
                lastTitleCellScanCount = titleCells.count
                // A registrar callback may retire a view while its value changes; snapshot this bounded live set so
                // that removal cannot mutate the dictionary being traversed. `publish` rejects a retired snapshot.
                for cell in Array(titleCells.values) { cell.publish(byID[cell.identifier]) }
            }
            if built.searchableChanged {
                activeSearchableItems = next.searchableItems
                searchableContentRevision &+= 1
            }
            if built.projectionChanged {
                replaceProjection(
                    with: next,
                    watchlistChanged: built.watchlistChanged,
                    continueWatchingChanged: built.continueWatchingChanged,
                    watchedChanged: built.watchedChanged
                )
            }
            if built.rawChanged || built.projectionChanged || built.searchableChanged {
                contentRevision &+= 1
                publishedVersion &+= 1
            }
            tasteFingerprint = built.tasteFingerprint
            activeOrder = records
            activeOrderPositions = Dictionary(
                uniqueKeysWithValues: records.enumerated().map { ($0.element.id, $0.offset) }
            )
            needingDisplay = next.needingDisplay
            appliedSequence = sequence
            appliedRevision = revision
            return true
        }
        return isCurrent(expectedGeneration)
    }

    /// The published state, as a build compares against it.
    private var published: LibraryCollections {
        LibraryCollections(
            byID: byID, watchlist: watchlist, continueWatching: continueWatching,
            watched: watched, searchableItems: activeSearchableItems, needingDisplay: needingDisplay
        )
    }

    /// Publish only the collections whose values changed. Observation tracks these independently: assigning an
    /// equal Watchlist or Continue Watching array for a write that changed only Seen needlessly invalidates every
    /// owned Home rail even though its durable, visible input is identical. Full builds pass their off-main
    /// comparisons through, so suppressing that publication adds no main-actor collection scan.
    private func replaceProjection(
        with next: LibraryCollections,
        watchlistChanged: Bool? = nil,
        continueWatchingChanged: Bool? = nil,
        watchedChanged: Bool? = nil
    ) {
        if watchlistChanged ?? (watchlist != next.watchlist) { watchlist = next.watchlist }
        if continueWatchingChanged ?? (continueWatching != next.continueWatching) {
            continueWatching = next.continueWatching
        }
        if watchedChanged ?? (watched != next.watched) { watched = next.watched }
    }

    /// After a write to the one record `id`: rebuild from the last read with that record replaced, rather than
    /// reading the whole library again (the player saves a film's progress every 30 s). A full refresh instead
    /// whenever the last read may not be the baseline — another read in flight, none yet — or the record's place
    /// in the store's order could have moved: added, removed, or re-dated.
    private func refresh(patching id: MediaIdentifier, expectedGeneration: UInt64) async {
        guard isCurrent(expectedGeneration) else { return }
        let stored = await store.item(id)
        guard isCurrent(expectedGeneration) else { return }
        guard readsInFlight == 0, appliedSequence > 0, let stored, stored.isActive,
              let index = activeOrder.firstIndex(where: { $0.id == id }), activeOrder[index].addedAt == stored.addedAt
        else { return await refresh(waitForDisplay: false, expectedGeneration: expectedGeneration) }
        var records = activeOrder
        records[index] = stored
        readSequence &+= 1
        let sequence = readSequence
        readsInFlight += 1
        // The store moved past the revision read last; the next refresh reads it whole.
        let applied = await apply(records, revision: nil, sequence: sequence, expectedGeneration: expectedGeneration)
        readsInFlight -= 1
        guard applied else { return }
        scheduleDisplayHydration(needingDisplay, expectedGeneration: expectedGeneration)
    }

    /// Re-derive the collections for a changed presentation scope from the records last read.
    private func publish() {
        publishedVersion &+= 1
        let next = LibraryCollections.projecting(activeOrder, allowed: presentationAllowed)
        needingDisplay = next.needingDisplay
        guard watchlist != next.watchlist || continueWatching != next.continueWatching || watched != next.watched
        else { return }
        replaceProjection(with: next)
        contentRevision &+= 1
    }

    /// Exact membership edits only affect those titles. Keep every unrelated projection warm and avoid the
    /// main-actor O(all records) redaction/partition pass used for a policy-scope replacement.
    private func publish(changedTitles: Set<MediaIdentifier>) {
        guard !changedTitles.isEmpty else { return }
        publishedVersion &+= 1
        var next = published
        let inspected = next.reproject(
            changedTitles, rawByID: byID, positions: activeOrderPositions, allowed: presentationAllowed
        )
        selectiveProjectionRecords += inspected
        guard inspected > 0 else { return }
        needingDisplay = next.needingDisplay
        guard watchlist != next.watchlist || continueWatching != next.continueWatching || watched != next.watched
        else { return }
        replaceProjection(with: next)
        contentRevision &+= 1
    }

    /// Fetch title/poster for any active record that has none and write it back, then re-publish — so a
    /// tracker/companion-pulled bare id doesn't stay a nameless placeholder. Self-healing: repairs records
    /// already sitting in the store and any future bare write; each id is attempted once per session.
    private func scheduleDisplayHydration(_ records: [LibraryRecord], expectedGeneration: UInt64) {
        guard isCurrent(expectedGeneration) else { return }
        let id = UUID()
        displayHydrationTasks[id] = Task { @MainActor [weak self] in
            await self?.hydrateMissingDisplay(records, expectedGeneration: expectedGeneration)
            self?.displayHydrationTasks[id] = nil
        }
    }

    /// How many titles' display is looked up at once. One after another, a launch with 25 incomplete records waited
    /// 25 round trips — over 3 s on a phone — before any of them showed.
    static let displayLookupWidth = 6

    /// What hydration learnt about one record: its looked-up display (nil on a miss), or whether the presentation
    /// gate admitted a record whose display was already complete.
    private enum DisplayLookup: Sendable {
        case item(MediaItem?)
        case admitted(Bool)
    }

    private func hydrateMissingDisplay(_ records: [LibraryRecord], expectedGeneration: UInt64) async {
        guard isCurrent(expectedGeneration), let resolveDisplay else { return }
        // Any record missing a display field (`needsDisplayRefresh`) → re-fetch, so existing records backfill
        // newly-added fields, not just brand-new bare ids. New fields extend that property, not this filter. One TMDB
        // left incomplete is looked up again only once `needsDisplayLookup` says its answer could have changed.
        let checkedAt = now()
        let bare = records.filter {
            ($0.needsDisplayLookup(at: checkedAt) || presentationAllowed?.contains($0.id) == false)
                && !hydratingDisplay.contains($0.id)
        }
        guard !bare.isEmpty else { return }
        bare.forEach { hydratingDisplay.insert($0.id) }
        let span = Perf.begin("library: display hydration")
        let authorizeDisplay = authorizeDisplay
        let lookups = await orderedConcurrentMap(bare, maxConcurrent: Self.displayLookupWidth) { record in
            // Nothing to fetch, held back only by the gate: the gate is asked, and nothing is fetched.
            if !record.needsDisplayLookup(at: checkedAt), let authorizeDisplay {
                return (record, DisplayLookup.admitted(await authorizeDisplay(record.id)))
            }
            return (record, DisplayLookup.item(await resolveDisplay(record.id)))
        }
        guard isCurrent(expectedGeneration) else { Perf.discard(span); return }
        let updates = displayUpdates(lookups, checkedAt: checkedAt)
        // Every answer in one transaction, rather than a commit per title.
        var stored = false
        if !updates.isEmpty {
            stored = (try? await performRuntimeWrite(expectedGeneration: expectedGeneration) { [self] in
                try await runtimeUpsertAll(updates, expectedGeneration: expectedGeneration)
            }) != nil
        }
        guard isCurrent(expectedGeneration) else { Perf.discard(span); return }
        Perf.end(span, "\(bare.count) title(s), \(updates.count) written, at most \(Self.displayLookupWidth) at once")
        if stored {
            await refresh(waitForDisplay: false, expectedGeneration: expectedGeneration)
        }
    }

    /// The records hydration changed, and each title it should ask about again on the next refresh let go.
    private func displayUpdates(_ lookups: [(LibraryRecord, DisplayLookup)],
                                checkedAt: Date) -> [LibraryRecord] {
        var updates: [LibraryRecord] = []
        for (record, lookup) in lookups {
            switch lookup {
            case .item(let item?):
                var updated = record
                updated.title = item.title
                updated.posterPath = item.posterPath
                updated.year = item.year
                if !item.genreIDs.isEmpty { updated.genreIDs = item.genreIDs }
                if item.voteAverage > 0 { updated.voteAverage = item.voteAverage }
                // Still incomplete: TMDB has nothing more yet, so the next lookup waits (`needsDisplayLookup`).
                if updated.needsDisplayRefresh { updated.displayCheckedAt = checkedAt }
                // An answer that changes nothing writes nothing: a write moves the store's revision, which makes
                // the next library push stage the whole library again.
                if updated != record { updates.append(updated) }
            case .item(nil), .admitted(false):
                // Attempted is cleared on a miss (#34), which is nearly always transient — a timeout, a cold
                // launch before the key is live, a 429 off the shared proxy. Keeping it set made one miss
                // permanent for the session, and both Watchlist and Watched filter on `posterPath != nil`, so
                // the record was invisible on every surface while everything around it appeared. A refusal is
                // asked again too: the gate's answer can rest on Atlas evidence that was not there yet.
                hydratingDisplay.remove(record.id)
            case .admitted(true):
                break
            }
        }
        return updates
    }

    private func isCurrent(_ expectedGeneration: UInt64) -> Bool {
        runtimeActive && runtimeGeneration == expectedGeneration && !Task.isCancelled
    }

    private func currentRuntimeGeneration() -> UInt64? {
        runtimeActive && runtimeWritable && !Task.isCancelled ? runtimeGeneration : nil
    }

    private func isWritableCurrent(_ expectedGeneration: UInt64) -> Bool {
        runtimeWritable && isCurrent(expectedGeneration)
    }

    private func performRuntimeWrite(
        expectedGeneration: UInt64,
        operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard self?.isWritableCurrent(expectedGeneration) == true else { throw CancellationError() }
            try await operation()
            guard self?.isWritableCurrent(expectedGeneration) == true else { throw CancellationError() }
        }
        runtimeWriteTasks[id] = task
        defer { runtimeWriteTasks[id] = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func runtimeUpsert(
        _ item: LibraryRecord, expectedGeneration: UInt64,
        token supplied: LibraryRuntimeWriteFence.Token? = nil
    ) async throws {
        if let store = store as? any RuntimeFencedLibraryStore {
            guard let token = supplied ?? runtimeWriteFence.token(
                requiring: expectedGeneration
            ) else { throw CancellationError() }
            guard try await store.upsert(
                item, fence: runtimeWriteFence, token: token
            ) else { throw CancellationError() }
            return
        }
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
        try await store.upsert(item)
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
    }

    private func runtimeUpsert(_ item: LibraryRecord, ifViewing expectedViewing: Int,
                               expectedGeneration: UInt64,
                               token supplied: LibraryRuntimeWriteFence.Token? = nil) async throws {
        if let store = store as? any RuntimeFencedLibraryStore {
            guard let token = supplied ?? runtimeWriteFence.token(
                requiring: expectedGeneration
            ) else { throw CancellationError() }
            guard try await store.upsert(
                item, ifViewing: expectedViewing,
                fence: runtimeWriteFence, token: token
            ) else { throw CancellationError() }
            return
        }
        guard isWritableCurrent(expectedGeneration),
              try await store.upsert(item, ifViewing: expectedViewing) else { throw CancellationError() }
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
    }

    private func runtimeUpsertAll(_ items: [LibraryRecord], expectedGeneration: UInt64) async throws {
        if let store = store as? any RuntimeFencedLibraryStore {
            guard let token = runtimeWriteFence.token(requiring: expectedGeneration) else {
                throw CancellationError()
            }
            guard try await store.upsertAll(
                items, fence: runtimeWriteFence, token: token
            ) else { throw CancellationError() }
            return
        }
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
        _ = try await store.upsertAll(items)
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
    }

    private func runtimeCommit(_ item: LibraryRecord, events: [TrackerEvent],
                               expectedGeneration: UInt64,
                               token supplied: LibraryRuntimeWriteFence.Token? = nil) async throws {
        if let store = store as? any RuntimeFencedLibraryStore {
            guard let token = supplied ?? runtimeWriteFence.token(
                requiring: expectedGeneration
            ) else { throw CancellationError() }
            guard try await store.commit(
                item, events: events, fence: runtimeWriteFence, token: token
            ) else { throw CancellationError() }
            return
        }
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
        try await store.commit(item, events: events)
        guard isWritableCurrent(expectedGeneration) else { throw CancellationError() }
    }

    private func scheduleRuntimeWrite(
        expectedGeneration: UInt64,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        guard isWritableCurrent(expectedGeneration) else { return }
        let id = UUID()
        let task = Task<Void, any Error> { @MainActor [weak self] in
            defer { self?.runtimeWriteTasks[id] = nil }
            guard self?.isWritableCurrent(expectedGeneration) == true else { return }
            try await operation()
        }
        runtimeWriteTasks[id] = task
    }
    /// The active record for an id (nil if absent) — the shared id→record lookup, so callers (the Watchlist
    /// cells) reuse this one dictionary instead of rebuilding their own per render.
    public func record(_ id: MediaIdentifier) -> LibraryRecord? {
        _ = byIDRevision
        return byID[id]
    }
    /// Exact local-store read for a durability decision after a write reports no mutation. Ordinary presentation and
    /// player ticks use `record(_:)`; this bounded read is reserved for the final handoff receipt, where treating an
    /// already-durable no-op as failure would strand the viewer. The runtime fence prevents a retired profile's row
    /// from becoming evidence for its replacement.
    public func durableRecord(_ id: MediaIdentifier) async -> LibraryRecord? {
        guard let expectedGeneration = currentRuntimeGeneration() else { return nil }
        let record = await store.item(id)
        guard isCurrent(expectedGeneration) else { return nil }
        return record
    }
    /// Every active record by id, as `record(_:)` reads them: a copy for work done off the main actor.
    public var recordsByID: [MediaIdentifier: LibraryRecord] {
        _ = byIDRevision
        return byID
    }

    /// Acquire the backing cell for `LibraryTitleObserver`. Unlike `record(_:)`, reading the cell observes only
    /// this title; unlike the old global cache, the observer retires it with the mounted view generation.
    func observeTitle(_ id: MediaIdentifier) -> LibraryTitleCell {
        let cell = LibraryTitleCell(identifier: id, record: byID[id], library: self)
        titleCells[cell.token] = cell
        return cell
    }

    func retireTitleCell(_ cell: LibraryTitleCell) {
        guard titleCells[cell.token] === cell else { return }
        titleCells[cell.token] = nil
    }

    var activeTitleCellCount: Int { titleCells.count }

    public func isInWatchlist(_ id: MediaIdentifier) -> Bool { record(id)?.status.value == .watchlist }
    public func isWatched(_ id: MediaIdentifier) -> Bool { record(id)?.status.value == .watched }
    public func reaction(for id: MediaIdentifier) -> Reaction? { record(id)?.reaction.value }

    /// Drop watched titles when hide-watched is on (V2-35); a no-op otherwise.
    public func hidingWatched(_ items: [MediaItem], when hideWatched: Bool) -> [MediaItem] {
        guard hideWatched else { return items }
        return items.filter { !isWatched($0.identifier) }
    }

    /// The resume fraction (0…1) for an in-progress title, or nil — drives the Continue-Watching
    /// progress bar on its poster wherever it appears.
    public func progressFraction(for id: MediaIdentifier) -> Double? {
        guard let record = record(id), record.status.value == .inProgress else { return nil }
        return record.progress.value
    }

    /// Toggle "Seen" (the watched status) — independent of the love/like/dislike reaction.
    @discardableResult
    public func toggleWatched(_ item: MediaItem, at asOf: Date? = nil) async -> Bool {
        await setWatched(item, watched: !isWatched(item.identifier), at: asOf)
    }

    /// Set an exact Seen state. Unlike a toggle, this is safe to repeat after an ambiguous or refused attempt: a
    /// Retry reasserts the viewer's original intent instead of undoing a newer durable answer.
    @discardableResult
    public func setWatched(_ item: MediaItem, watched: Bool, at asOf: Date? = nil,
                           whilePresenting lease: PresentationLease? = nil,
                           canCommit externalCanCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let mayCommit: @MainActor @Sendable () -> Bool = { [weak self] in
            guard externalCanCommit() else { return false }
            guard let lease else { return true }
            return self?.permitsPresentation(lease) == true && lease.identifier == item.identifier
        }
        guard mayCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        let record = await base(item)
        guard mayCommit(), isCurrent(expectedGeneration) else { return false }
        let currentlyWatched = record.isActive && record.status.value == .watched
        guard currentlyWatched != watched else { return true }
        let when = asOf ?? now()
        let updated = watched ? LibraryStateMachine.markWatched(record, at: when)
                              : LibraryStateMachine.unwatch(record, at: when)
        return await commit(updated, journalFrom: record, asOf: asOf,
                            expectedGeneration: expectedGeneration, canCommit: mayCommit,
                            fencesExactTitle: lease != nil)
    }

    /// Existing record (display refreshed), or a new one seeded from `item`'s display.
    private func base(_ item: MediaItem) async -> LibraryRecord {
        if var existing = await store.item(item.id) {
            existing.title = item.title
            existing.posterPath = item.posterPath
            existing.year = item.year
            if !item.genreIDs.isEmpty { existing.genreIDs = item.genreIDs }
            if item.voteAverage > 0 { existing.voteAverage = item.voteAverage }
            return existing
        }
        return LibraryRecord(id: item.identifier, addedAt: now(),
                           title: item.title, posterPath: item.posterPath, year: item.year,
                           genreIDs: item.genreIDs,
                           voteAverage: item.ratingSource == .tmdb && item.voteAverage > 0 ? item.voteAverage : nil,
                           at: Date(timeIntervalSince1970: 0))
    }

    private func base(_ id: MediaIdentifier) async -> LibraryRecord {
        await store.item(id) ?? LibraryRecord(id: id, addedAt: now(), at: Date(timeIntervalSince1970: 0))
    }

    @discardableResult
    public func toggleWatchlist(_ item: MediaItem) async -> Bool {
        await setWatchlist(item, listed: !isInWatchlist(item.identifier))
    }

    /// Set an exact Watchlist state, returning only after the durable store accepted it and the title readback was
    /// published. This desired-state form is what retryable UI uses; callers that genuinely want a toggle retain the
    /// wrapper above.
    @discardableResult
    public func setWatchlist(_ item: MediaItem, listed: Bool,
                             whilePresenting lease: PresentationLease? = nil,
                             canCommit externalCanCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard !Task.isCancelled else { return false }
        let id = UUID()
        let predecessor = watchlistMutations[item.identifier]?.1
        let mutation = Task { @MainActor [weak self] in
            _ = await predecessor?.value
            guard let self, !Task.isCancelled else { return false }
            return await self.commitWatchlist(
                item, listed: listed, whilePresenting: lease, canCommit: externalCanCommit
            )
        }
        watchlistMutations[item.identifier] = (id, mutation)
        let result = await withTaskCancellationHandler {
            await mutation.value
        } onCancel: {
            mutation.cancel()
        }
        if watchlistMutations[item.identifier]?.0 == id { watchlistMutations[item.identifier] = nil }
        return result
    }

    private func commitWatchlist(_ item: MediaItem, listed: Bool,
                                 whilePresenting lease: PresentationLease?,
                                 canCommit externalCanCommit: @escaping @MainActor () -> Bool) async -> Bool {
        let mayCommit: @MainActor @Sendable () -> Bool = { [weak self] in
            guard externalCanCommit() else { return false }
            guard let lease else { return true }
            return self?.permitsPresentation(lease) == true && lease.identifier == item.identifier
        }
        guard mayCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        let record = await base(item)
        guard mayCommit(), isCurrent(expectedGeneration) else { return false }
        let currentlyListed = record.isActive && record.status.value == .watchlist
        guard currentlyListed != listed else { return true }
        let updated = listed ? LibraryStateMachine.addToWatchlist(record, at: now())
                             : LibraryStateMachine.remove(record, at: now())
        return await commit(updated, journalFrom: record,
                            expectedGeneration: expectedGeneration, canCommit: mayCommit,
                            fencesExactTitle: lease != nil)
    }

    /// Add a title to the watchlist without toggling (companion push from the phone, COMP-07).
    /// Idempotent: applies the add transition unconditionally, so it's safe even when the in-memory
    /// index is stale (a returning drain won't accidentally toggle an existing entry off).
    ///
    /// `asOf` (every write below takes one) stamps the change at that time instead of now: an assistant's request is
    /// made as of the moment it was sent, so a change made after it is never overridden (den-spec assistant-v1 §6).
    @discardableResult
    public func addToWatchlist(_ item: MediaItem, at asOf: Date? = nil,
                               canCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        guard canCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        let before = await base(item)
        guard canCommit(), isCurrent(expectedGeneration) else { return false }
        return await commit(LibraryStateMachine.addToWatchlist(before, at: asOf ?? now()),
                            journalFrom: before, asOf: asOf,
                            expectedGeneration: expectedGeneration, canCommit: canCommit)
    }

    @discardableResult
    public func react(_ item: MediaItem, _ reaction: Reaction?, at asOf: Date? = nil,
                      whilePresenting lease: PresentationLease? = nil,
                      canCommit externalCanCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let mayCommit: @MainActor @Sendable () -> Bool = { [weak self] in
            guard externalCanCommit() else { return false }
            guard let lease else { return true }
            return self?.permitsPresentation(lease) == true && lease.identifier == item.identifier
        }
        guard mayCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        let before = await base(item)
        guard mayCommit(), isCurrent(expectedGeneration) else { return false }
        let visibleReaction = before.isActive ? before.reaction.value : nil
        guard visibleReaction != reaction else { return true }
        let when = asOf ?? now()
        var updated = LibraryStateMachine.react(before, reaction, at: when)
        if reaction != nil, !before.isActive { updated.isDeleted = Stamped(false, at: when) }
        return await commit(updated,
                            journalFrom: before, asOf: asOf,
                            expectedGeneration: expectedGeneration, canCommit: mayCommit,
                            fencesExactTitle: lease != nil)
    }

    /// `syncsSoon` as `EpisodeProgressStore.record` takes it: false for the player's periodic save.
    @discardableResult
    public func updateProgress(_ id: MediaIdentifier, to progress: Double, timeSeconds: Double? = nil,
                               playing: Bool? = nil,
                               at asOf: Date? = nil, syncsSoon: Bool = true,
                               preservingNewer: Bool = false, expectedViewing: Int? = nil,
                               whilePresenting lease: PresentationLease? = nil) async -> Bool {
        let mayCommit: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let lease else { return true }
            return self?.permitsPresentation(lease, for: id) == true
        }
        guard mayCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        var record = await base(id)
        guard mayCommit(), isCurrent(expectedGeneration) else { return false }
        guard expectedViewing == nil || (record.viewing ?? 0) == expectedViewing else { return false }
        if preservingNewer, let asOf, max(record.progress.at, record.status.at) > asOf { return true }
        // Periodic paused ticks carry `syncsSoon == false` and `playing == false`. When the durable row already holds
        // this exact active position, skip restamping and SQLite writes; explicit pause/exit writes pass
        // `syncsSoon == true` and still restamp once.
        if !syncsSoon, playing == false, asOf == nil,
           Self.matchesUnchangedProgress(record, progress: progress, timeSeconds: timeSeconds, playing: playing) {
            return true
        }
        // A local playback receipt is an action after every field this runtime has already observed, including a
        // peer whose clock was slightly ahead. Keep explicit as-of receipts at their supplied time so stale remote
        // work still loses; otherwise issue the same monotonic Date stamp as other viewer actions.
        let latest = max(record.status.at, record.reaction.at, record.isDeleted.at, record.progress.at)
        let issuedAt = asOf ?? max(now(), latest.addingTimeInterval(0.002))
        record.timeSeconds = timeSeconds ?? record.timeSeconds   // absolute position, for "time left" (like episodes)
        record.playing = playing
        return await commit(LibraryStateMachine.updateProgress(record, to: progress, at: issuedAt),
                            syncsSoon: syncsSoon, patching: true, expectedGeneration: expectedGeneration,
                            expectedViewing: expectedViewing, canCommit: mayCommit,
                            fencesExactTitle: lease != nil)
    }

    private static func matchesUnchangedProgress(
        _ record: LibraryRecord, progress: Double, timeSeconds: Double?, playing: Bool?
    ) -> Bool {
        let clamped = min(1, max(0, progress))
        let nextSeconds = timeSeconds ?? record.timeSeconds
        let statusMatches: Bool
        if clamped >= LibraryRecord.watchedThreshold {
            statusMatches = record.status.value == .watched
        } else if clamped > 0 {
            statusMatches = record.status.value == .inProgress
        } else {
            statusMatches = true
        }
        return record.isActive
            && record.progress.value == clamped
            && record.timeSeconds == nextSeconds
            && record.playing == playing
            && statusMatches
    }

    @discardableResult
    public func markWatched(_ id: MediaIdentifier, at asOf: Date? = nil,
                            whilePresenting lease: PresentationLease? = nil,
                            canCommit externalCanCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let mayCommit: @MainActor @Sendable () -> Bool = { [weak self] in
            guard externalCanCommit() else { return false }
            guard let lease else { return true }
            return self?.permitsPresentation(lease, for: id) == true
        }
        guard mayCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        let before = await base(id)
        guard mayCommit(), isCurrent(expectedGeneration) else { return false }
        return await commit(LibraryStateMachine.markWatched(before, at: asOf ?? now()),
                            journalFrom: before, asOf: asOf,
                            expectedGeneration: expectedGeneration, canCommit: mayCommit,
                            fencesExactTitle: lease != nil)
    }

    /// The Seen toggle turned off for an id alone, as `markWatched(_:)` turns it on. A title that isn't watched has
    /// nothing to clear and is left as it is.
    @discardableResult
    public func markUnwatched(_ id: MediaIdentifier, at asOf: Date? = nil,
                              whilePresenting lease: PresentationLease? = nil,
                              canCommit externalCanCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let mayCommit: @MainActor @Sendable () -> Bool = { [weak self] in
            guard externalCanCommit() else { return false }
            guard let lease else { return true }
            return self?.permitsPresentation(lease) == true && lease.identifier == id
        }
        guard mayCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        let before = await base(id)
        guard mayCommit(), isCurrent(expectedGeneration) else { return false }
        guard before.isActive, before.status.value == .watched else { return true }
        return await commit(LibraryStateMachine.unwatch(before, at: asOf ?? now()),
                            journalFrom: before, asOf: asOf,
                            expectedGeneration: expectedGeneration, canCommit: mayCommit,
                            fencesExactTitle: lease != nil)
    }

    /// AUD-02 — keep the library flag in sync with episode completion so all watch-state consumers
    /// (Seen button, Hide-Watched, Watched section) agree on one source. When every episode of a
    /// series is watched, write the library `.watched` status (idempotent); the consumers are all
    /// library-based, so they then count the series too.
    ///
    /// `completedAt` is when the episode marks that complete the series were made, from a caller that reconciles a
    /// series it did not just complete (Detail, on open). A watchlist add, removal or un-see stamped after it is the
    /// viewer's later choice and stands: a finished series can go back on the watchlist for its next season. Nil
    /// means the caller has just completed the series itself.
    @discardableResult
    public func syncSeriesWatched(_ item: MediaItem, isComplete: Bool, completedAt: Date? = nil,
                                  whilePresenting lease: PresentationLease? = nil) async -> Bool {
        let mayCommit: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let lease else { return true }
            return self?.permitsPresentation(lease) == true && lease.identifier == item.identifier
        }
        guard mayCommit() else { return false }
        guard isComplete, !isWatched(item.identifier) else { return true }
        guard let expectedGeneration = currentRuntimeGeneration() else { return false }
        let record = await base(item)
        guard mayCommit(), isCurrent(expectedGeneration) else { return false }
        if let completedAt, max(record.status.at, record.isDeleted.at) > completedAt { return true }
        return await commit(LibraryStateMachine.markWatched(record, at: now()),
                            expectedGeneration: expectedGeneration, canCommit: mayCommit,
                            fencesExactTitle: lease != nil)
    }

    @discardableResult
    public func remove(_ id: MediaIdentifier, at asOf: Date? = nil,
                       canCommit: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        // Only de-watchlist a title that was actually on the watchlist. SIMKL's list-remove is
        // `/sync/history/remove` with a bare id, which removes the item ENTIRELY (watched history AND the
        // watchlist entry) — so pushing it for a *watched* title being removed from the local library would
        // wipe its SIMKL watch history. A watchlist item has no watched history, so the bare-id remove there
        // is safe.
        guard canCommit(), let expectedGeneration = currentRuntimeGeneration() else { return false }
        let before = await base(id)
        guard canCommit(), isCurrent(expectedGeneration) else { return false }
        return await commit(LibraryStateMachine.remove(before, at: asOf ?? now()),
                            journalFrom: before, asOf: asOf,
                            expectedGeneration: expectedGeneration, canCommit: canCommit)
    }

    // MARK: - Tracker sync (TRACK-01 P3/P4/P5) — user-origin push; echo-safe pull.
    // Writes go through `pushOutbox` (durable + retried); pulls read `watchSync` directly. Only user
    // actions enqueue — a pull applies straight to the store and never pushes back (the echo guard).

    /// Push a watched **movie** to the trackers. Series watched flows from episode scrobbles in the player,
    /// not here. Only called from user actions — never from a pull.
    private func pushWatched(_ id: MediaIdentifier) {
        guard id.mediaType == .movie, let pushOutbox,
              let expectedGeneration = currentRuntimeGeneration() else { return }
        let now = now()
        scheduleRuntimeWrite(expectedGeneration: expectedGeneration) {
            await pushOutbox.enqueue(PendingPush(kind: .watched, id: id, at: now, enqueuedAt: now))
        }
    }
    /// Mirror a local un-watch out (movies only) so a later full pull doesn't resurrect the title.
    private func pushUnwatched(_ id: MediaIdentifier) {
        guard id.mediaType == .movie, let pushOutbox,
              let expectedGeneration = currentRuntimeGeneration() else { return }
        let now = now()
        scheduleRuntimeWrite(expectedGeneration: expectedGeneration) {
            await pushOutbox.enqueue(PendingPush(kind: .unwatched, id: id, at: now, enqueuedAt: now))
        }
    }
    /// Push a manual episode watched / un-watch to the trackers (durable outbox). Called from the
    /// episode-row "Mark Watched" action — a **user** action, never a pull. Playing an episode already
    /// scrobbles it; this covers marking one Seen without playing (which otherwise never reached the trackers).
    public func pushEpisodeWatched(series id: MediaIdentifier, season: Int, episode: Int, watched: Bool) {
        guard let pushOutbox, let expectedGeneration = currentRuntimeGeneration() else { return }
        let now = now()
        let push = PendingPush(kind: watched ? .watched : .unwatched, id: id,
                               season: season, episode: episode, at: now, enqueuedAt: now)
        scheduleRuntimeWrite(expectedGeneration: expectedGeneration) { await pushOutbox.enqueue(push) }
    }

    /// Push a whole batch of episode watched/un-watch marks in one drain — for "mark the series Seen"
    /// (every episode) so it lands as a single batched POST per tracker, not one per episode.
    func pushEpisodesWatched(series id: MediaIdentifier,
                             episodes: [(season: Int, episode: Int)], watched: Bool) {
        guard let pushOutbox, !episodes.isEmpty,
              let expectedGeneration = currentRuntimeGeneration() else { return }
        let now = now()
        let kind: PendingPush.Kind = watched ? .watched : .unwatched
        let pushes = episodes.map {
            PendingPush(kind: kind, id: id, season: $0.season, episode: $0.episode, at: now, enqueuedAt: now)
        }
        scheduleRuntimeWrite(expectedGeneration: expectedGeneration) {
            await pushOutbox.enqueueBatch(pushes)
        }
    }
    private func pushListChange(_ id: MediaIdentifier, added: Bool) {
        guard let pushOutbox, let expectedGeneration = currentRuntimeGeneration() else { return }
        let now = now()
        scheduleRuntimeWrite(expectedGeneration: expectedGeneration) {
            await pushOutbox.enqueue(PendingPush(kind: .list, id: id, added: added, at: now, enqueuedAt: now))
        }
    }
    private func pushRating(_ id: MediaIdentifier, _ reaction: Reaction?) {
        guard let pushOutbox, let expectedGeneration = currentRuntimeGeneration() else { return }
        let now = now()
        scheduleRuntimeWrite(expectedGeneration: expectedGeneration) {
            await pushOutbox.enqueue(PendingPush(
                kind: .rating, id: id, rating: Self.rating(for: reaction), at: now, enqueuedAt: now
            ))
        }
    }
    /// Another device's edits, read from the record log, sent on to the trackers like this TV's own (Den Web epic
    /// §C) — so a title added or marked watched on the web reaches SIMKL too.
    public func pushFromLog(_ intents: [TrackerIntent]) async {
        guard let pushOutbox, !intents.isEmpty,
              let expectedGeneration = currentRuntimeGeneration() else { return }
        let now = now()
        let pushes = intents.map { intent -> PendingPush in
            switch intent {
            case .listed(let id, let at):
                PendingPush(kind: .list, id: id, added: true, at: at, enqueuedAt: now)
            case .watched(let id, let season, let episode, let at):
                PendingPush(kind: .watched, id: id, season: season, episode: episode, at: at, enqueuedAt: now)
            case .reacted(let id, let reaction, let at):
                PendingPush(kind: .rating, id: id, rating: Self.rating(for: reaction), at: at, enqueuedAt: now)
            }
        }
        DenLog.shared.info(.library, "tracker push: \(pushes.count) edits from another device, via the library log")
        try? await performRuntimeWrite(expectedGeneration: expectedGeneration) {
            await pushOutbox.enqueueBatch(pushes)
        }
    }

    /// Map Den's love/like/dislike reaction to a 1–10 tracker rating (P5); `seen`/nil clears it.
    static func rating(for reaction: Reaction?) -> Int? {
        switch reaction {
        case .love: return 10
        case .like: return 7
        case .dislike: return 2
        case .seen, .none: return nil
        }
    }
    /// The inverse (P5 two-way): a tracker's 1–10 rating → a Den reaction, bucketed so an arbitrary rating
    /// set on the tracker maps sensibly and our own pushes round-trip (2→dislike, 7→like, 10→love).
    static func reaction(forRating rating: Int?) -> Reaction? {
        guard let rating else { return nil }
        switch rating {
        case ..<5: return .dislike   // 1–4
        case 5...7: return .like     // 5–7
        default: return .love        // 8–10
        }
    }
    /// A pulled watched mark's time, or `now` when the tracker supplied none (the epoch sentinel) — so a
    /// timeless mark (e.g. a SIMKL show-level completion) sorts as recently-synced, not at 1970.
    static func watchTime(_ watchedAt: Date, now: Date) -> Date {
        watchedAt.timeIntervalSince1970 > 0 ? watchedAt : now
    }

    /// Pull watched movies + the watchlist from the trackers and reconcile them locally — the "Connected"
    /// payoff + durability (restores a wiped watchlist). `since` gates SIMKL's delta; nil = full pull (at
    /// connect). Writes go **straight to the store** (echo guard — a pull never pushes back).
    /// Apply one tracker watched-mark. Returns whether it changed anything.
    ///
    /// Stamped at the tracker's watch time, not `now()` — WatchSync deduped to the earliest `watchedAt`,
    /// so the Watched section keeps true chronology and a pull won't LWW-out a fresher local edit. A mark
    /// with no known time (epoch sentinel) falls back to `now()` so it doesn't sort at 1970.
    private func applyWatchedMark(_ mark: WatchedMark, expectedGeneration: UInt64) async -> Bool {
        let existing = await store.item(mark.item.id)
        guard isCurrent(expectedGeneration) else { return false }
        guard existing?.status.value != .watched else { return false }
        if let existing, max(existing.status.at, existing.isDeleted.at) >= mark.watchedAt { return false }
        let at = Self.watchTime(mark.watchedAt, now: now())
        let base = existing ?? LibraryRecord(id: mark.item.id, addedAt: at, at: Date(timeIntervalSince1970: 0))
        return (try? await performRuntimeWrite(expectedGeneration: expectedGeneration) { [self] in
            try await runtimeUpsert(
                LibraryStateMachine.markWatched(base, at: at), expectedGeneration: expectedGeneration
            )
        }) != nil
    }

    /// Apply one tracker watchlist entry. Returns whether it changed anything.
    private func applyWatchlistEntry(_ entry: WatchlistEntry, expectedGeneration: UInt64) async -> Bool {
        let existing = await store.item(entry.id)
        guard isCurrent(expectedGeneration) else { return false }
        if let existing, existing.status.value != .none || existing.isDeleted.value { return false }
        if let existing, existing.status.at > entry.addedAt { return false }
        let addedAt = Self.watchTime(entry.addedAt, now: now())
        let base = existing ?? LibraryRecord(id: entry.id, addedAt: addedAt, at: Date(timeIntervalSince1970: 0))
        return (try? await performRuntimeWrite(expectedGeneration: expectedGeneration) { [self] in
            try await runtimeUpsert(
                LibraryStateMachine.addToWatchlist(base, at: addedAt), expectedGeneration: expectedGeneration
            )
        }) != nil
    }

    /// Apply one tracker rating change as a reaction. Returns whether it changed anything.
    ///
    /// Skipped when the local reaction already matches, or when the local one is newer — a pull must not
    /// LWW-out a reaction the viewer set more recently than the tracker recorded theirs.
    private func applyRatingChange(_ change: RatingChange, expectedGeneration: UInt64) async -> Bool {
        let reaction = Self.reaction(forRating: change.rating)
        let existing = await store.item(change.id)
        guard isCurrent(expectedGeneration) else { return false }
        if reaction == nil && existing == nil { return false }
        if existing?.reaction.value == reaction { return false }
        if let existing, existing.reaction.at >= change.ratedAt { return false }
        let base = existing ?? LibraryRecord(id: change.id, addedAt: change.ratedAt, at: Date(timeIntervalSince1970: 0))
        return (try? await performRuntimeWrite(expectedGeneration: expectedGeneration) { [self] in
            try await runtimeUpsert(
                LibraryStateMachine.react(base, reaction, at: change.ratedAt), expectedGeneration: expectedGeneration
            )
        }) != nil
    }

    @discardableResult
    // Cancellation checks keep a tracker response from writing after its profile runtime ended.
    // swiftlint:disable:next cyclomatic_complexity
    public func syncFromTrackers(since: Date?) async -> TrackerPullResult {
        guard let watchSync, !watchSync.isEmpty,
              let expectedGeneration = currentRuntimeGeneration() else { return .empty }
        let pull = await watchSync.pullSnapshots()
        guard isCurrent(expectedGeneration) else { return pull }
        var changed = false
        // Union semantics throughout: a pull adds what the tracker knows and never downgrades a local
        // record. Movies and whole shows (SIMKL "completed") mark watched identically — SIMKL is
        // show-level only, so neither touches per-episode progress.
        for mark in pull.watchedMovies {
            guard isCurrent(expectedGeneration) else { return pull }
            if await applyWatchedMark(mark, expectedGeneration: expectedGeneration) { changed = true }
        }
        for mark in pull.watchedShows {
            guard isCurrent(expectedGeneration) else { return pull }
            if await applyWatchedMark(mark, expectedGeneration: expectedGeneration) { changed = true }
        }
        // Watchlist → add for titles with no meaningful local record; a removal tombstone or an existing
        // watched/listed record is left untouched. Preserve the tracker's added-at as
        // the record's addedAt so the watchlist keeps its chronology instead of collapsing to "added now".
        for entry in pull.watchlist {
            guard isCurrent(expectedGeneration) else { return pull }
            if await applyWatchlistEntry(entry, expectedGeneration: expectedGeneration) { changed = true }
        }
        if isCurrent(expectedGeneration),
           await applyWatchlistRemovals(pull.watchlistSnapshots, since: since,
                                        expectedGeneration: expectedGeneration) { changed = true }
        // Ratings → local reaction (P5 two-way, LWW by ratedAt). Skip when we already hold that opinion
        // (absorbs the echo of our own pushed rating) or a fresher local reaction exists.
        for change in pull.ratings {
            guard isCurrent(expectedGeneration) else { return pull }
            if await applyRatingChange(change, expectedGeneration: expectedGeneration) { changed = true }
        }
        if changed { await refresh(waitForDisplay: false, expectedGeneration: expectedGeneration) }
        return pull
    }

    /// Mirror removals made on a tracker (P6) — the half that lets a watchlist be managed from a phone.
    ///
    /// Every guard lives in `WatchlistReconciler`; this only supplies the facts and applies the verdict. The
    /// snapshot is recorded per tracker AFTERWARDS so the next pull compares against what we actually saw,
    /// and only for trackers that enumerated their whole list — otherwise a failed fetch would overwrite the
    /// baseline with an empty set and the transition would be lost.
    private func applyWatchlistRemovals(_ snapshots: [WatchlistReconciler.Snapshot], since: Date?,
                                        expectedGeneration: UInt64) async -> Bool {
        guard isCurrent(expectedGeneration) else { return false }
        guard let snapshotStore else { return false }
        let watchlisted = Set(byID.values.filter { $0.status.value == .watchlist }.map(\.id))
        // A title the user touched locally after the last pull: their intent is newer than the tracker's.
        // Only meaningful for a DELTA pull — on a full pull `since` is nil, and treating that as "everything
        // is newer" would disable removals entirely (it did). The remaining guards still hold: a candidate
        // must have been in the tracker's own last snapshot and be absent from every complete tracker.
        let changedLocally: Set<MediaIdentifier> = since.map { cutoff in
            Set(byID.values.filter { $0.status.at > cutoff }.map(\.id))
        } ?? []
        // Not `uniqueKeysWithValues:` — that traps if two trackers ever report the same id, and a crash on
        // the sync path is a far worse outcome than collapsing a duplicate.
        var lastSeen: [TrackerID: Set<MediaIdentifier>] = [:]
        for snapshot in snapshots where lastSeen[snapshot.tracker] == nil {
            lastSeen[snapshot.tracker] = snapshotStore.snapshot(for: snapshot.tracker)
        }

        let outcome = WatchlistReconciler.decide(.init(
            snapshots: snapshots, lastSeen: lastSeen,
            locallyWatchlisted: watchlisted, locallyChangedSinceSync: changedLocally))

        // Record the new baseline regardless of the verdict — but only from complete enumerations.
        guard recordTrackerSnapshots(snapshots, in: snapshotStore,
                                     expectedGeneration: expectedGeneration) else { return false }

        switch outcome {
        case .none:
            return false
        case .refusedTooMany(let count):
            DenLog.shared.error(.library, """
                tracker-sync: refusing to mirror \(count) watchlist removals in one pull — a bad fetch is \
                likelier than intent; remove locally if it was deliberate
                """)
            return false
        case .remove(let ids):
            return await applyTrackerRemovals(ids, expectedGeneration: expectedGeneration)
        }
    }

    private func recordTrackerSnapshots(_ snapshots: [WatchlistReconciler.Snapshot],
                                        in snapshotStore: any TrackerListSnapshotStore,
                                        expectedGeneration: UInt64) -> Bool {
        for snapshot in snapshots where snapshot.isComplete {
            guard isCurrent(expectedGeneration) else { return false }
            snapshotStore.setSnapshot(snapshot.entries, for: snapshot.tracker)
        }
        return true
    }

    private func applyTrackerRemovals(_ ids: Set<MediaIdentifier>,
                                      expectedGeneration: UInt64) async -> Bool {
        var changed = false
        for id in ids {
            guard isCurrent(expectedGeneration) else { return changed }
            guard let existing = byID[id] else { continue }
            // Applied straight to the store, never through `remove(_:)` — that would push the removal
            // back out to every tracker, which is both an echo and a way for one tracker's state to
            // propagate to another.
            let removed = LibraryStateMachine.remove(existing, at: now())
            if (try? await performRuntimeWrite(expectedGeneration: expectedGeneration) { [self] in
                try await runtimeUpsert(removed, expectedGeneration: expectedGeneration)
            }) != nil {
                changed = true
            }
        }
        return changed
    }

    /// Persist a record + refresh; on a write failure, surface `lastError` and DON'T refresh over
    /// the failed write (UX-06). `patching` republishes from that one record (`refresh(patching:)`) rather than
    /// reading the whole library again.
    ///
    /// `asOf` (an assistant's request, den-spec assistant-v1 §6) stamps what the transition changed at that time, not
    /// after the state it replaces, and leaves a field alone that already holds a stamp at or after it: a request never
    /// overrides a change made after it was sent.
    @discardableResult
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    private func commit(_ record: LibraryRecord, journalFrom original: LibraryRecord? = nil,
                        asOf: Date? = nil, syncsSoon: Bool = true, patching: Bool = false,
                        expectedGeneration: UInt64,
                        expectedViewing: Int? = nil,
                        canCommit: @escaping @MainActor () -> Bool = { true },
                        fencesExactTitle: Bool = false) async -> Bool {
        let mayCommit = { [weak self] in
            canCommit() && self?.isCurrent(expectedGeneration) == true
        }
        guard mayCommit(), let writeToken = runtimeWriteFence.token(
            for: fencesExactTitle ? record.id : nil, requiring: expectedGeneration
        ) else { return false }
        do {
            var recorded = record
            let previous = await store.item(record.id)
                ?? LibraryRecord(id: record.id, addedAt: record.addedAt, at: Date(timeIntervalSince1970: 0))
            guard mayCommit() else { return false }
            var events: [TrackerEvent] = []
            if let original {
                // Date-backed native state still issues monotonically increasing milliseconds, including
                // reassertions and actions after reading a peer whose clock is ahead.
                let last = max(previous.status.at, previous.reaction.at, previous.isDeleted.at, previous.progress.at)
                let issued = asOf ?? max(now(), last.addingTimeInterval(0.002))
                let later = { (held: Date) in asOf.map { held < $0 } ?? true }
                // Only fields changed by THIS transition are intent. An awaited store read can see a
                // concurrent edit; never restamp stale unrelated values as if the viewer chose them.
                recorded = LibraryReconciler.merge(previous, record)
                // Another desired-state caller may have committed this exact status while this caller was
                // suspended reading its stale base row. The durable row already proves the requested outcome;
                // restamping it would manufacture a second tracker event for one idempotent intent.
                let statusTransitionAlreadyApplied = original.status.value != record.status.value
                    && previous.status.value == record.status.value
                if original.status != record.status,
                   !statusTransitionAlreadyApplied,
                   later(previous.status.at) {
                    recorded.status = record.status; recorded.status.at = issued
                }
                if original.reaction != record.reaction, later(previous.reaction.at) {
                    recorded.reaction = record.reaction; recorded.reaction.at = issued
                }
                if original.isDeleted != record.isDeleted, later(previous.isDeleted.at) {
                    recorded.isDeleted = record.isDeleted; recorded.isDeleted.at = issued
                }
                if original.progress != record.progress, later(previous.progress.at) {
                    recorded.progress = record.progress; recorded.progress.at = issued
                    recorded.timeSeconds = record.timeSeconds
                    recorded.viewing = max(previous.viewing ?? 0, original.viewing ?? 0) + max(0, (record.viewing ?? 0) - (original.viewing ?? 0))
                }
                let device = deviceIdentity().id
                let before = TitleRow(record: previous, device: device, known: nil)
                let after = TitleRow(record: recorded, device: device, known: before)
                for stamp in Set([after.status.at, after.reaction.at, after.deleted.at]) {
                    if let event = try TrackerEvent.capture(before: .title(before), after: .title(after), at: stamp) {
                        events.append(event)
                    }
                }
            }
            var outgoing: [PendingPush] = []
            if !events.isEmpty {
                let current = WireRow.title(TitleRow(record: recorded, device: events[0].at.d, known: events[0].after.title))
                outgoing = try events.flatMap { try $0.pushes(current: current) }
            }
            guard mayCommit() else { return false }
            // A retry after an ambiguous handoff, or an as-of request older than the durable row, is successful
            // without rewriting the same SQLite bytes or waking sync. The state already proves the requested
            // outcome, and the assistant receipt can now be recorded exactly once.
            if recorded == previous, events.isEmpty {
                if patching {
                    await refresh(patching: recorded.id, expectedGeneration: expectedGeneration)
                } else {
                    await refresh(waitForDisplay: false, expectedGeneration: expectedGeneration)
                }
                return mayCommit()
            }
            try await performRuntimeWrite(expectedGeneration: expectedGeneration) { [self] in
                if let expectedViewing {
                    guard events.isEmpty else { throw CancellationError() }
                    try await runtimeUpsert(
                        recorded, ifViewing: expectedViewing, expectedGeneration: expectedGeneration,
                        token: writeToken
                    )
                } else {
                    try await runtimeCommit(
                        recorded, events: events, expectedGeneration: expectedGeneration,
                        token: writeToken
                    )
                }
            }
            guard mayCommit() else { return false }
            if let pushOutbox, !outgoing.isEmpty {
                try await performRuntimeWrite(expectedGeneration: expectedGeneration) {
                    await pushOutbox.enqueueEvents(outgoing)
                }
            }
            guard mayCommit() else { return false }
            lastError = nil
            if patching {
                await refresh(patching: recorded.id, expectedGeneration: expectedGeneration)
            } else {
                await refresh(waitForDisplay: false, expectedGeneration: expectedGeneration)
            }
            guard mayCommit() else { return false }
            if !outgoing.isEmpty { onLocalLibraryActivity?(outgoing) }
            if syncsSoon { onChange?() }
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard isCurrent(expectedGeneration) else { return false }
            // The viewer gets the short message; the log gets what actually happened. Without this a commit
            // that fails is indistinguishable from a button that did nothing — the failure has no other trace.
            DenLog.shared.error(.library, "library commit failed for \(record.id): \(DenLog.errorClass(error))")
            lastError = "Couldn’t save that — try again."
            return false
        }
    }
}

public extension LibraryModel {
    /// Seconds to resume an in-progress title at (UX-01), by the shared rule (`PlaybackResume.movieStart`).
    func resumeStart(for id: MediaIdentifier, runtimeMinutes: Int?) -> TimeInterval {
        guard let record = record(id), record.status.value == .inProgress else { return 0 }
        return PlaybackResume.movieStart(progress: record.progress.value, seconds: record.timeSeconds,
                                         runtimeMinutes: runtimeMinutes)
    }

    /// All active records (for taste insights — top genres etc.).
    var allActiveRecords: [LibraryRecord] {
        _ = byIDRevision
        return Array(byID.values)
    }

    /// Persist display metadata without changing watch status. `canCommit` fences profile switches that happen
    /// while the existing record is being fetched, before this method can write into the captured profile library.
    func seedDisplay(_ item: MediaItem,
                     canCommit: @escaping @MainActor () -> Bool = { true }) async {
        guard let expectedGeneration = currentRuntimeGeneration() else { return }
        let record = await base(item)
        guard isCurrent(expectedGeneration), canCommit() else { return }
        await commit(record, expectedGeneration: expectedGeneration, canCommit: canCommit)
    }
}
