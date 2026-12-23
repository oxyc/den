import Foundation
// swiftlint:disable file_length

/// One queued local→tracker write (TRACK-01 P3, durable outbox). The library enqueues these on a user
/// action; the outbox delivers them to `WatchSync` and **retains any that fail** so a swallowed 429/5xx or
/// an app-kill mid-push isn't lost — the pull side only converges tracker→local, so a lost push is
/// otherwise permanent. Every op is idempotent, so a retry that re-sends is harmless.
public struct PendingPush: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case watched, unwatched, list, rating }
    public var kind: Kind
    public var id: MediaIdentifier
    /// Episode coordinates for a watched/un-watched push of a single episode; nil for a movie or a whole
    /// title. Carried so an episode "Seen"/un-mark reaches the tracker with its show + season + number.
    public var season: Int?
    public var episode: Int?
    public var added: Bool      // .list — add vs remove
    public var rating: Int?     // .rating — 1…10, nil = clear
    public var at: Date         // watched_at / rated_at to send
    public var enqueuedAt: Date
    /// Trackers that have already accepted this write. Optional so a queue persisted by an older build
    /// still decodes (it simply starts with nothing delivered). Without this, delivery was all-or-nothing
    /// across every tracker: one refusing tracker retained the batch forever AND re-sent it to the trackers
    /// that had already taken it, on every single drain.
    public var deliveredTo: [String]?
    /// Stable identity for journal replay; completed entries are receipts, not outgoing work.
    public var eventID: String?
    public var stamp: WireStamp?
    public var completed: Bool?
    public var attempts: Int?
    public var retryAfter: Date?
    public var baseline: Bool?
    /// Pins retries to the credential first targeted. A reconnect/account switch cannot silently replay
    /// old edits into another account; unmatched work stays pending for explicit reconciliation.
    public var accounts: [String: String]?
    /// Ready-build settlement evidence. Keys are provider names; values are stable provider account ids.
    public var acknowledgedAccounts: [String: String]?
    public var acknowledgedRemoteRatings: [String: Int]?
    public var orphanRetiredAccounts: [String: String]?
    public var discardedAccounts: [String: String]?
    /// A disconnected-provider discard has no account to bind to. It is sticky for that provider and is
    /// deliberately distinct from an account discard, which never carries to a later account.
    public var discardedProviders: [String]?

    var deliveredIDs: Set<TrackerID> { Set((deliveredTo ?? []).compactMap(TrackerID.init(rawValue:))) }

    public init(kind: Kind, id: MediaIdentifier, season: Int? = nil, episode: Int? = nil,
                added: Bool = true, rating: Int? = nil, at: Date, enqueuedAt: Date) {
        self.kind = kind
        self.id = id
        self.season = season
        self.episode = episode
        self.added = added
        self.rating = rating
        self.at = at
        self.enqueuedAt = enqueuedAt
    }

    /// A delivered event id, in the shape the queue is persisted in.
    ///
    /// A receipt is consulted for its id and nothing else: the dedupe set is rebuilt from it, and no other
    /// field is read back. The rest is placeholder, and never reaches the durable store, which keeps a
    /// receipt as its id alone. Only an id-bearing push is ever marked completed, so this shape loses none.
}

/// The durable push queue (TRACK-01 P3). Persists pending writes via an injected sink and drains them into
/// `WatchSync`, keeping any that don't deliver for the next drain (launch / foreground). Coalesces by axis
/// so the newest intent for a title wins. Headless-testable: persistence + the sync facade are injected.
public actor PushOutbox {
    var pending: [PendingPush]
    /// The ids of delivered events: receipts, not outgoing work. They are what stops a command regenerated with
    /// the same event id being delivered twice — the dedupe set is rebuilt from what was persisted, so a dropped
    /// receipt re-admits its push after a relaunch. They stay saved, and stay out of `pending`, which every scan,
    /// batch and identity binding walks on every single drain.
    ///
    /// A receipt cannot expire, so neither an age cutoff nor a count cap is available: a baseline command's id is
    /// minted from the library row's own stamp, so reconciliation regenerates the identical id out of that row on
    /// every pass for as long as the row holds that state, and evicting one would write it to the trackers again.
    /// What is bounded instead is the cost — the id is the only field read back, and the durable store folds the
    /// whole set into a single row rather than a re-encoded `PendingPush` each.
    var receipts: [String: PendingPush]
    private var eventIDs: Set<String>
    /// Who this drain expects an acknowledgement from: every tracker, less any refusing the credential.
    var owedTrackers: Set<TrackerID>
    /// The refusal set the previous drain saw, so a change is announced once instead of every few seconds.
    private var lastRefusing: Set<TrackerID>?
    let sync: WatchSync
    /// Whether any tracker is connected, so there is somewhere for a reconciled command to go.
    public nonisolated var hasConnectedTracker: Bool { sync.anyConnected }
    private let requireJournal: Bool
    private let persist: @Sendable ([PendingPush]) -> Void
    private let durablePersist: (@Sendable ([PendingPush]) throws -> Void)?
    public private(set) var persistenceError: String?
    private var draining = false
    /// The queue as last saved. A save re-encodes every row and receipt, and a sync that changed nothing used to
    /// pay that three times over; an unchanged queue is not saved again.
    private var saved: (pending: [PendingPush], receipts: [String: PendingPush])?
    /// The last reconcile's commands, with the queue as it left it (`reconcileEvents`).
    private var lastReconciled: (pushes: [PendingPush], pending: [PendingPush])?
    /// How many reconciles walked their commands: a test's view that a repeated one does not.
    private(set) var reconcilesApplied = 0
    /// Reads the saved queue, once, on this actor's first use: decoding it was main-thread work at launch.
    private var loader: (@Sendable () -> [PendingPush])?

    /// How many outgoing list removals within `removalWindow` still count as a person removing titles one at a
    /// time. A TV remote makes 20-in-2-minutes an implausible pace to sustain, and the cost of being wrong is
    /// asymmetric: a dropped removal is a manual tidy-up, an unguarded burst is the user's whole watchlist.
    static let removalBurstLimit = 20
    static let removalWindow: TimeInterval = 120
    private var removalTimestamps: [Date] = []
    private var removalCircuitOpen = false
    private let clock: @Sendable () -> Date
    /// A sample in [0, 1] spreading each retry — see `scheduleRetry`.
    private let jitter: @Sendable () -> Double
    /// The pause between batches in a drain; injectable so tests need not wait it out.
    private let sleep: @Sendable (Duration) async throws -> Void
    /// The most a retry is pushed back past its due moment, as a share of the wait.
    static let retryJitter = 0.25

    /// `load`, when given, supplies the saved queue in place of `initial`. It runs on this actor the first time the
    /// queue is used, not here, so whoever builds the outbox — the app, on the main actor at launch — never decodes it.
    public init(sync: WatchSync, initial: [PendingPush] = [], load: (@Sendable () -> [PendingPush])? = nil,
                requireJournal: Bool = false,
                persist: @escaping @Sendable ([PendingPush]) -> Void = { _ in },
                durablePersist: (@Sendable ([PendingPush]) throws -> Void)? = nil,
                clock: @escaping @Sendable () -> Date = { Date() },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.sync = sync
        self.requireJournal = requireJournal
        let restored = Self.restored(initial, requireJournal: requireJournal)
        self.pending = restored.pending
        self.receipts = restored.receipts
        self.eventIDs = restored.eventIDs
        self.loader = load
        self.owedTrackers = sync.trackerIDs
        self.persist = persist
        self.durablePersist = durablePersist
        self.clock = clock
        self.jitter = jitter
        self.sleep = sleep
    }

    /// Whether the removal circuit has tripped this process (tests + diagnostics).
    public var removalGuardTripped: Bool { removalCircuitOpen }

    public var count: Int {
        loadIfNeeded()
        return pending.filter { $0.completed != true }.count
    }
    public var isEmpty: Bool {
        loadIfNeeded()
        return !pending.contains { $0.completed != true }
    }
    public var hasDueWork: Bool {
        loadIfNeeded()
        return pending.contains(where: isReady)
    }

    private func isReady(_ push: PendingPush) -> Bool {
        push.completed != true && (!requireJournal || push.eventID != nil) && (push.retryAfter ?? .distantPast) <= clock()
    }
    private var reportedNothingDue: String?

    func persistPending() -> Bool {
        if persistenceError == nil, let saved, saved.pending == pending, saved.receipts == receipts { return true }
        do {
            let rows = pending + receipts.values
            if let durablePersist { try durablePersist(rows) } else { persist(rows) }
            persistenceError = nil
            saved = (pending, receipts)
            return true
        } catch {
            persistenceError = "Tracker delivery paused: its queue could not be saved."
            DenLog.shared.error(.library, "tracker outbox persistence failed; sends paused")
            FailureAudit.report(operation: .persistence, kind: .storage, errorClass: .unknown, module: .app)
            return false
        }
    }

    public func enqueueEvents(_ pushes: [PendingPush]) async {
        loadIfNeeded()
        append(Self.inStampOrder(pushes))
        guard persistPending() else { return }
        Task { await drain() }
    }

    private func current(_ push: PendingPush) -> Bool {
        persistenceError == nil
            && pending.contains { $0.eventID == push.eventID && $0.orderingStamp == push.orderingStamp && $0.completed != true }
    }

    private func acknowledge(_ ids: Set<String>, tracker: TrackerID, remoteRatings: [String: Int]) {
        // Read once: each read is a Keychain lookup of the tracker's credential.
        let account = sync.libraryAccounts[tracker.rawValue]
        for index in pending.indices where pending[index].eventID.map(ids.contains) == true {
            let done = pending[index].deliveredIDs.union([tracker])
            pending[index].deliveredTo = done.map(\.rawValue).sorted()
            if let account {
                pending[index].acknowledgedAccounts = (pending[index].acknowledgedAccounts ?? [:])
                    .merging([tracker.rawValue: account]) { _, new in new }
            }
            if let eventID = pending[index].eventID, let rating = remoteRatings[eventID] {
                pending[index].acknowledgedRemoteRatings = (pending[index].acknowledgedRemoteRatings ?? [:])
                    .merging([tracker.rawValue: rating]) { _, new in new }
            }
            if done.isSuperset(of: owedTrackers) { pending[index].completed = true }
        }
        guard persistPending() else { return }
    }

    /// Who is refusing the credential, and so is not owed this drain's work.
    ///
    /// A tracker that can't be reached is having an outage: its commands are retained until it answers. A
    /// tracker refusing the CREDENTIAL answers every call the same way for as long as the key stays bad, so
    /// counting it as owed means nothing in the queue can ever complete — one dead app registration froze a
    /// 634-command backlog that the other tracker had already taken, re-attempted every few seconds forever.
    /// If EVERY tracker refuses, none is dropped: there is then no healthy provider whose acceptance could
    /// stand for delivery, and the whole backlog is retained.
    private func noteRefusals() async {
        let all = sync.trackerIDs
        let refusing = await sync.refusingTrackers().intersection(all)
        owedTrackers = refusing == all ? all : all.subtracting(refusing)
        guard refusing != lastRefusing else { return }
        lastRefusing = refusing
        guard !refusing.isEmpty, refusing != all else { return }
        DenLog.shared.error(.library, "tracker push: \(refusing.map(\.rawValue).sorted().joined(separator: ", ")) "
            + "is refusing the credential — dropping it from the writes still owed. Reconnect it to resume.")
    }

    /// Add writes in order. A reconcile hands over every command it implies, nearly all of them already known by
    /// id; the delivery identities — a Keychain read of each tracker's credential — are read once, and only when a
    /// push is actually new.
    private func append(_ pushes: [PendingPush]) {
        var identities: [String: String]?
        for push in pushes {
            var push = push
            if let eventID = push.eventID, eventIDs.contains(eventID) { continue }
            if push.eventID != nil && push.accounts == nil {
                let current = identities ?? sync.deliveryIdentities
                identities = current
                push.accounts = current
            }
            guard !pending.contains(where: { $0.axisKey == push.axisKey && $0.orderingStamp > push.orderingStamp }) else {
                continue
            }
            for index in pending.indices where pending[index].axisKey == push.axisKey && pending[index].eventID != nil {
                pending[index].completed = true
            }
            pending.removeAll { $0.axisKey == push.axisKey && $0.eventID == nil }
            pending.append(push)
            if let eventID = push.eventID { eventIDs.insert(eventID) }
        }
    }

    /// Add a write (coalescing an older same-axis one) and try to deliver right away.
    public func enqueue(_ push: PendingPush) async {
        loadIfNeeded()
        guard admitRemoval(push) else { return }
        append([push])
        guard persistPending() else { return }
        await drain()
    }

    /// Circuit-breaker for outgoing **list removals** — the only push that destroys data on the far side.
    ///
    /// A removal reaches here only from an explicit, one-title-at-a-time user action, so a burst of them is
    /// not a person: it's a bug, a bad migration, or a restore replaying an empty library. Without this, such
    /// a burst would faithfully empty the user's tracker watchlists, which no undo in this app can
    /// repair. Additions, watched marks and ratings are unaffected — re-adding is harmless.
    ///
    /// Deliberately conservative in the safe direction: on tripping we DROP the removals (they simply don't
    /// propagate) rather than queue them, and we stay tripped for the rest of the process. Losing a removal
    /// costs the user one manual tidy-up; losing the watchlist costs them the list.
    private func admitRemoval(_ push: PendingPush) -> Bool {
        guard push.kind == .list, push.added == false else { return true }
        let now = clock()
        removalTimestamps.removeAll { now.timeIntervalSince($0) > Self.removalWindow }
        removalTimestamps.append(now)
        if removalTimestamps.count > Self.removalBurstLimit {
            if !removalCircuitOpen {
                removalCircuitOpen = true
                let burst = removalTimestamps.count
                DenLog.shared.error(.library, """
                    tracker-push: outgoing watchlist removals tripped the burst guard \
                    (\(burst)) — dropping them so a local wipe can't empty the trackers
                    """)
            }
            return false
        }
        return !removalCircuitOpen
    }

    /// Add many writes, then drain once — for a bulk action (e.g. marking every episode of a series
    /// watched) so it becomes one batched POST per tracker instead of one drain per item.
    public func enqueueBatch(_ pushes: [PendingPush]) async {
        // A batch is for bulk ADDITIONS (e.g. marking a whole series watched). List removals are never
        // legitimately bulk, so they're refused here outright rather than rate-limited.
        let pushes = pushes.filter { !($0.kind == .list && $0.added == false) }
        guard !pushes.isEmpty else { return }
        loadIfNeeded()
        append(pushes)
        guard persistPending() else { return }
        await drain()
    }

    /// Deliver everything pending; retain any that fail. Re-runs while it makes progress so a write
    /// enqueued mid-drain (the actor suspends across each `await`) is picked up in the same pass.
    public func drain() async {
        guard !draining else { return }   // one drain at a time; a concurrent enqueue re-triggers below
        loadIfNeeded()
        guard bindDeliveryIdentities() else { return }
        draining = true
        let queued = count
        await noteRefusals()
        var attempted = false
        defer {
            draining = false
            retireCompleted()
            logDrain(queued: queued, attempted: attempted)
        }
        // Loop while a pass delivers anything — picks up a write coalesced/appended mid-drain (the actor
        // suspends across each `await`). Stops when a whole pass delivers nothing (all remaining failed).
        var progressed = true
        var batchesLeft = 5 // yield to fresh shared-log changes during a large outage recovery
        while progressed {
            progressed = false
            // Pace between kinds so at most one tracker POST leaves per second.
            var first = true
            for batch in readyBatches() where !batch.isEmpty {
                guard batchesLeft > 0, !Task.isCancelled else { return }
                batchesLeft -= 1
                if !first { try? await sleep(.seconds(1)) }   // ~1/sec across kinds
                first = false
                attempted = true
                switch await settle(batch) {
                case .progressed: progressed = true
                case .stalled: break
                case .abort: return
                }
            }
        }
        guard persistPending() else { return }
    }

    /// Stamp each journalled push with the account it is owed to, so a later delivery can prove it is
    /// talking to the account the intent was recorded against. False when that cannot be recorded, which
    /// stops the drain — delivering work whose binding was never written is how a push lands twice.
    private func bindDeliveryIdentities() -> Bool {
        let identities = sync.deliveryIdentities
        for index in pending.indices where pending[index].eventID != nil && pending[index].completed != true {
            var bindings = pending[index].accounts ?? [:]
            for (provider, identity) in identities where bindings[provider] == nil { bindings[provider] = identity }
            pending[index].accounts = bindings
        }
        for index in orphanedPushIndices(pending, identities: identities) {
            var retired = pending[index].orphanRetiredAccounts ?? [:]
            for (provider, account) in pending[index].accounts ?? [:]
            where identities[provider] != nil && identities[provider] != account {
                retired[provider] = account
            }
            pending[index].orphanRetiredAccounts = retired
            pending[index].completed = true
        }
        return persistPending()
    }

    /// Say what actually left. A push that never leaves is indistinguishable from one that did, right up
    /// until the tracker turns out not to have the title. "Delivered" means every tracker took it — one
    /// banked by a tracker and refused by another is retained, so the count alone reads like nothing
    /// shipped; name who is still owed, or a working tracker looks broken.
    /// Only a drain that actually sent something reports. A pass with nothing due — every entry waiting out its
    /// backoff — used to log the full backlog as if it had just failed to deliver it, every few seconds, forever.
    private func logDrain(queued: Int, attempted: Bool) {
        guard queued > 0 else { return }
        guard attempted else { return noteNothingDue(queued: queued) }
        let owed = pending.filter { $0.completed != true }
            .reduce(into: Set<TrackerID>()) { $0.formUnion(owedTrackers.subtracting($1.deliveredIDs)) }
        func names(_ ids: Set<TrackerID>) -> String { ids.map(\.rawValue).sorted().joined(separator: ", ") }
        let tail = owed.isEmpty ? "" : " (still owed: \(names(owed)))"
        let dropped = sync.trackerIDs.subtracting(owedTrackers)
        let refused = dropped.isEmpty ? "" : " (not owed: \(names(dropped)) — refusing the credential)"
        DenLog.shared.info(.library,
            "tracker push drain: \(max(0, queued - count))/\(queued) completed or superseded, "
            + "\(count) retained\(tail)\(refused)")
    }

    /// Why a drain sent nothing: a backoff and a queue that can never move look alike. On change only.
    private func noteNothingDue(queued: Int) {
        let state = "\(queued)"
        guard state != reportedNothingDue else { return }
        reportedNothingDue = state
        let when = pending.filter { $0.completed != true && !isReady($0) }.compactMap(\.retryAfter).min()
            .map { " — earliest retry \(TrackerDate.string(from: $0))" } ?? ""
        DenLog.shared.info(.library, "tracker push drain: nothing due, \(queued) retained\(when)")
    }

    /// Batch by kind: N marks become ONE array → one POST per tracker (trackers cap POSTs at ~1/sec and their
    /// sync endpoints take arrays, so a per-item loop would 429 on e.g. marking a whole season Seen).
    /// Grouped by kind AND by what has already been delivered, so a batch half-accepted by one tracker
    /// isn't re-sent to it alongside a fresh push.
    private func readyBatches() -> [[PendingPush]] {
        let ready = pending.filter {
            $0.completed != true && (!requireJournal || $0.eventID != nil)
                && ($0.retryAfter ?? .distantPast) <= clock()
        }
        let groups = Dictionary(grouping: ready) {
            "\($0.kind.rawValue)|\($0.added)|\($0.rating == nil)|\($0.eventID != nil)"
                + "|\(($0.deliveredTo ?? []).sorted().joined(separator: ","))"
        }
        return groups.keys.sorted().flatMap { (groups[$0] ?? []).chunked(100).map(Array.init) }
    }

    /// What one batch did to the backlog. `.abort` is persistence or the retry policy failing: the drain
    /// stops rather than spinning on work it cannot record.
    private enum BatchOutcome { case progressed, stalled, abort }

    /// Settle one batch by the route its contents allow: a fully journalled batch is judged by what each
    /// tracker acknowledged, anything else by the fan-out call alone.
    private func settle(_ batch: [PendingPush]) async -> BatchOutcome {
        if batch.allSatisfy({ $0.eventID != nil }) { return await settleJournal(batch) }
        return await settlePlain(batch, alreadyDone: batch.first?.deliveredIDs ?? [])
    }

    /// Settle a journalled batch against what each tracker acknowledged.
    private func settleJournal(_ batch: [PendingPush]) async -> BatchOutcome {
        var progressed = false
        let acknowledgements = await sync.deliverJournal(batch,
            current: { push in await self.current(push) },
            acknowledge: { ids, tracker, ratings in
                await self.acknowledge(ids, tracker: tracker, remoteRatings: ratings)
            })
        let notBefore = await sync.consumeRetryAfter()
        for original in batch {
            guard let eventID = original.eventID,
                  let index = pending.firstIndex(where: { $0.eventID == eventID }) else { continue }
            if pending[index].completed == true { progressed = true; continue }
            let done = pending[index].deliveredIDs.union(acknowledgements[eventID] ?? [])
            pending[index].deliveredTo = done.map(\.rawValue).sorted()
            if done.isSuperset(of: owedTrackers) {
                pending[index].completed = true
                progressed = true
            } else {
                let attempts = min((original.attempts ?? 0) + 1, 10)
                pending[index].attempts = attempts
                guard scheduleRetry(index, attempts: attempts, notBefore: notBefore) else { return .abort }
            }
        }
        guard persistPending() else { return .abort }
        return progressed ? .progressed : .stalled
    }

    /// Settle a batch with no journal entries: delivery is judged by the fan-out call alone.
    private func settlePlain(_ batch: [PendingPush], alreadyDone: Set<TrackerID>) async -> BatchOutcome {
        var progressed = false
        let delivered = await deliver(batch, skipping: alreadyDone)
        let notBefore = await sync.consumeRetryAfter()
        if delivered.isSuperset(of: owedTrackers) {
            // Exact-identity removal: a newer coalesced push (same axisKey, appended mid-drain)
            // is a different value and survives to the next pass.
            for index in pending.indices where batch.contains(pending[index]) && pending[index].eventID != nil {
                pending[index].completed = true
                pending[index].deliveredTo = delivered.map(\.rawValue).sorted()
            }
            pending.removeAll { $0.eventID == nil && batch.contains($0) }
            progressed = true
        } else if delivered != alreadyDone {
            // Partial: bank what landed so the next drain only retries the tracker that refused.
            // Deliberately NOT `progressed` — nothing left this pass that another pass could finish,
            // and re-looping would just ask the refusing tracker the same question twice per drain.
            let stamp = delivered.map(\.rawValue).sorted()
            let indices = pending.indices.filter { batch.contains(pending[$0]) }
            for index in indices { pending[index].deliveredTo = stamp }
        }
        // Persist after each batch, not only at the end of a long outage backlog.
        if !delivered.isSuperset(of: owedTrackers) {
            let identities = Set(batch.compactMap(\.eventID))
            for index in pending.indices where pending[index].completed != true
                && pending[index].eventID.map(identities.contains) == true {
                let attempts = min((pending[index].attempts ?? 0) + 1, 10)
                pending[index].attempts = attempts
                guard scheduleRetry(index, attempts: attempts, notBefore: notBefore) else { return .abort }
            }
        }
        guard persistPending() else { return .abort }
        return progressed ? .progressed : .stalled
    }

    /// When a push that didn't deliver is next due: the shared policy's capped exponential delay, never before
    /// `notBefore` (the window a tracker's 429 named), then pushed back by up to `retryJitter` of the wait so
    /// a backlog that failed together doesn't all come due, and hit the tracker, in the same second.
    private func scheduleRetry(_ index: Int, attempts: Int, notBefore: Date?) -> Bool {
        do {
            let now = clock()
            let due = try SyncCore.retry(attempts: attempts, now: now, retryAfter: notBefore)
            let spread = Swift.max(0, due.timeIntervalSince(now)) * Self.retryJitter * Swift.min(1, Swift.max(0, jitter()))
            pending[index].retryAfter = due.addingTimeInterval(spread)
            return true
        } catch {
            _ = persistPending()
            persistenceError = "Tracker retry policy failed; delivery paused."
            DenLog.shared.error(.library, "Tracker retry policy failed; retaining backlog")
            return false
        }
    }

    /// Deliver one same-kind batch as a single fan-out call (→ one POST per tracker).
    /// Platform transport and credentials remain outside the pure policy crate.
    private func deliver(_ batch: [PendingPush], skipping delivered: Set<TrackerID>) async -> Set<TrackerID> {
        guard let kind = batch.first?.kind else { return owedTrackers }
        switch kind {
        case .watched:
            let marks = batch.map { WatchedMark(item: TrackedItem(id: $0.id, season: $0.season, episode: $0.episode), watchedAt: $0.at) }
            return await sync.fanOut(skipping: delivered) { await $0.pushWatched(marks) }
        case .unwatched:
            let items = batch.map { TrackedItem(id: $0.id, season: $0.season, episode: $0.episode) }
            return await sync.fanOut(skipping: delivered) { await $0.pushUnwatched(items) }
        case .list:
            let changes = batch.map { ListChange(id: $0.id, added: $0.added) }
            return await sync.fanOut(skipping: delivered) { await $0.pushList(changes) }
        case .rating:
            let changes = batch.map { RatingChange(id: $0.id, rating: $0.rating, ratedAt: $0.at) }
            return await sync.fanOut(skipping: delivered) { await $0.pushRatings(changes) }
        }
    }
}

extension PushOutbox {
    /// A saved queue as the outbox holds it: outgoing work, receipts by event id, and every id it has seen.
    struct Restored {
        var pending: [PendingPush]
        var receipts: [String: PendingPush]
        var eventIDs: Set<String>
    }

    static func restored(_ initial: [PendingPush], requireJournal: Bool) -> Restored {
        // Rows with no event id are filtered out of every batch, so they could never leave (#33).
        let live = initial.filter { $0.completed != true }
        let deliverable = requireJournal ? live.filter { $0.eventID != nil } : live
        if live.count != deliverable.count {
            DenLog.shared.info(.library, "tracker outbox: dropped \(live.count - deliverable.count) rows with no event id")
        }
        let receipts = Dictionary(uniqueKeysWithValues: initial.filter { $0.completed == true }.compactMap { push in
            push.eventID.map { ($0, PendingPush.receipt(from: push)) }
        })
        return Restored(pending: deliverable, receipts: receipts, eventIDs: Set(initial.compactMap(\.eventID)))
    }

    /// Take in the saved queue, the first time anything asks for it.
    func loadIfNeeded() {
        guard let loader else { return }
        self.loader = nil
        let restored = Self.restored(loader(), requireJournal: requireJournal)
        pending = restored.pending
        receipts = restored.receipts
        eventIDs = restored.eventIDs
    }

    /// Move finished work out of the working set, keeping its id as a saved receipt. Saved now rather than by
    /// whichever call comes next, which would otherwise encode the whole queue for it; not while saving is paused.
    func retireCompleted() {
        guard pending.contains(where: { $0.completed == true }) else { return }
        for push in pending where push.completed == true {
            guard let id = push.eventID else { continue }
            receipts[id] = PendingPush.receipt(from: push)
        }
        pending.removeAll { $0.completed == true }
        if persistenceError == nil { _ = persistPending() }
    }

    /// `pushes` by `orderingStamp`, each stamp built once rather than in every comparison.
    static func inStampOrder(_ pushes: [PendingPush]) -> [PendingPush] {
        pushes.map { ($0.orderingStamp, $0) }.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

extension PushOutbox {
    /// A complete reconciliation of the journal's currently winning commands. Persist supersession before
    /// any request; retries of obsolete Seen/Like/undo commands must never restore stale state.
    public func reconcileEvents(_ pushes: [PendingPush]) async {
        loadIfNeeded()
        // The commands of the last reconcile, over the queue it left, supersede nothing and add nothing: only the drain
        // is due. A quiet library sync hands over the very array it handed last time (thousands of commands on a real
        // library), so the comparison is one of identity, where reconciling them again walked and sorted them all.
        if persistenceError == nil, let last = lastReconciled, last.pending == pending, last.pushes == pushes {
            await drain()
            return
        }
        reconcilesApplied += 1
        let current = Set(pushes.compactMap(\.eventID))
        for index in pending.indices where pending[index].eventID.map({ !current.contains($0) }) == true {
            pending[index].completed = true
        }
        append(Self.inStampOrder(pushes))
        guard persistPending() else { return }
        lastReconciled = (pushes, pending)
        await drain()
    }
}
