import Foundation

/// An authoritative, successfully refreshed provider snapshot. Unknown episode coverage is explicit:
/// an empty unsupported response must never authorize a destructive request.
public struct TrackerJournalSnapshot: Sendable {
    public var watched: [WatchedMark]
    public var watchlist: [WatchlistEntry]
    public var ratings: [RatingChange]
    public var episodesComplete: Bool

    public init(watched: [WatchedMark], watchlist: [WatchlistEntry], ratings: [RatingChange], episodesComplete: Bool) {
        self.watched = watched; self.watchlist = watchlist; self.ratings = ratings
        self.episodesComplete = episodesComplete
    }
}

/// One line per provider per outage, not one per batch per drain.
///
/// The preflight runs once per batch and a drain runs every few seconds, so a credential that stays bad wrote
/// the same error several times a second — and burying real failures in repetition is the fault this logging
/// exists to fix. Report the transition instead: the first failure, and any time the reason changes. A
/// successful preflight arms the next one, and says so.
private final class TransitionLog: @unchecked Sendable {
    /// Preflight snapshots that would not answer.
    static let preflight = TransitionLog()
    /// Commands the policy refuses to send, tallied by reason.
    static let held = TransitionLog()
    private let lock = NSLock()
    private var reported: [TrackerID: String] = [:]

    /// Whether this failure is news for `id`.
    func failed(_ id: TrackerID, reason: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard reported[id] != reason else { return false }
        reported[id] = reason
        return true
    }

    /// Whether `id` had been failing, and clears it.
    func recovered(_ id: TrackerID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard reported[id] != nil else { return false }
        reported[id] = nil
        return true
    }
}

struct JournalAcceptance: Sendable {
    var ids = Set<String>()
    var remoteRatings: [String: Int] = [:]
}

extension WatchTracker {
    /// What the shared policy says about each push: which are already satisfied at the provider (accepted
    /// without a call), and which still have to be sent. A policy that cannot answer retains the work —
    /// never an empty command set, which would read as "nothing to do".
    private func triage(_ batch: [PendingPush], snapshot: TrackerJournalSnapshot,
                        current: @Sendable (PendingPush) async -> Bool) async
        -> (accepted: JournalAcceptance, sends: [PendingPush]) {
        var accepted = JournalAcceptance()
        var sends: [PendingPush] = []
        var held: [String: Int] = [:]
        var heldItems: [String] = []
        for push in batch {
            guard await current(push) else { continue }
            guard let eventID = push.eventID else { continue }
            do {
                let decision = try SyncCore.decision(push, snapshot: snapshot, simkl: id == .simkl)
                switch decision.action {
                case .acknowledge:
                    accepted.ids.insert(eventID)
                    if push.kind == .rating,
                       let value = snapshot.ratings.first(where: { $0.id == push.id })?.rating {
                        accepted.remoteRatings[eventID] = value
                    }
                    continue
                case .hold, .superseded:
                    held[decision.reason, default: 0] += 1
                    heldItems.append("\(decision.reason) \(describe(push))")
                    continue
                case .send: break
                }
            } catch {
                DenLog.shared.error(.library, "Tracker policy unavailable; retaining pending work")
                continue
            }
            sends.append(push)
        }
        noteHeld(held, items: heldItems, of: batch.count)
        return (accepted, sends)
    }

    /// Name the commands the policy will not send, by reason.
    ///
    /// A held command is sent to nobody, acknowledged by nobody and logged by nobody, so a queue the policy can
    /// never release looks exactly like a queue with nothing due — the blind spot `preflight` already closes on
    /// its side. Some holds clear on their own (a snapshot catching up); others, like a remote watch whose order
    /// can't be established, never will, and those are only findable if the outbox says which reason it is
    /// stuck on. Reported on change alone, since a drain runs every few seconds.
    private func noteHeld(_ held: [String: Int], items: [String], of total: Int) {
        guard !held.isEmpty else {
            if TransitionLog.held.recovered(id) {
                DenLog.shared.info(.library, "tracker delivery: \(id.rawValue) is no longer holding commands")
            }
            return
        }
        let tally = held.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", ")
        guard TransitionLog.held.failed(id, reason: tally) else { return }
        DenLog.shared.error(.library, "tracker delivery: \(id.rawValue) is holding "
            + "\(held.values.reduce(0, +)) of \(total) command(s) the policy will not send — \(tally)")
        // Listed, not just counted: deciding whether a stuck backlog is worth keeping needs to know what is
        // in it. Chunked so one wedged batch cannot write an unreadably long line.
        let listed = min(items.count, 40)
        for start in stride(from: 0, to: listed, by: 8) {
            let slice = items[start..<min(start + 8, listed)]
            DenLog.shared.error(.library, "tracker delivery: held — \(slice.joined(separator: "; "))")
        }
    }

    /// One held command, compact enough to list a whole batch: what it would do, to which title, and how
    /// long it has been waiting.
    private func describe(_ push: PendingPush) -> String {
        "\(push.summary) \(Int(Date().timeIntervalSince(push.enqueuedAt) / 86_400))d"
    }

    /// The authoritative snapshot triage judges against, or nil with the reason said out loud.
    ///
    /// A preflight that cannot answer looks, from the outbox, exactly like a provider with nothing to
    /// acknowledge: both are an empty set, and the queue simply never drains. A snapshot that fails the same
    /// way on every drain is the whole bug, and swallowing it kept that invisible.
    private func preflight(commands: Int) async -> TrackerJournalSnapshot? {
        do {
            let snapshot = try await journalSnapshot()
            if TransitionLog.preflight.recovered(id) {
                DenLog.shared.info(.library, "tracker delivery: \(id.rawValue) preflight is answering again")
            }
            return snapshot
        } catch {
            if TransitionLog.preflight.failed(id, reason: "\(DenLog.errorClass(error))") {
                DenLog.shared.error(.library, "tracker delivery: \(id.rawValue) preflight snapshot unavailable — "
                    + "\(commands) command(s) retained, none acknowledged: \(DenLog.errorClass(error))")
            }
            return nil
        }
    }

    /// Deliver one batch to this provider, returning the commands it has accepted.
    ///
    /// No absence-derived removals: only journal commands may reach this path. A fresh snapshot protects newer
    /// remote edits; unknown ordering is retained for review/retry, never guessed to mean older. The account is
    /// re-checked around each call, so a credential replaced mid-flight is never credited with the delivery.
    func deliverJournal(_ batch: [PendingPush], current: @Sendable (PendingPush) async -> Bool) async -> JournalAcceptance {
        guard isConnected, let identity = deliveryIdentity,
              let snapshot = await preflight(commands: batch.count),
              deliveryIdentity == identity else { return JournalAcceptance() }
        var (accepted, sends) = await triage(batch, snapshot: snapshot, current: current)
        // Homogeneous groups, bounded by the outbox to 100. Never mix clears/removes with additions.
        let groups = Dictionary(grouping: sends) { "\($0.kind.rawValue):\($0.added):\($0.rating == nil)" }
        for key in groups.keys.sorted() {
            var group: [PendingPush] = []
            for push in groups[key] ?? [] where await current(push) { group.append(push) }
            guard deliveryIdentity == identity else { return accepted }
            guard let first = group.first else { continue }
            let delivered: Bool
            switch first.kind {
            case .watched:
                delivered = await pushWatched(group.map { WatchedMark(item: TrackedItem(id: $0.id, season: $0.season, episode: $0.episode), watchedAt: $0.at) })
            case .unwatched:
                delivered = await pushUnwatched(group.map { TrackedItem(id: $0.id, season: $0.season, episode: $0.episode) })
            case .list: delivered = await pushList(group.map { ListChange(id: $0.id, added: $0.added) })
            case .rating: delivered = await pushRatings(group.map { RatingChange(id: $0.id, rating: $0.rating, ratedAt: $0.at) })
            }
            if delivered && deliveryIdentity == identity { accepted.ids.formUnion(group.compactMap(\.eventID)) }
        }
        return accepted
    }
}

extension PendingPush {
    /// A queued row named for the log: what it would do, to which title, and which episode.
    public var summary: String {
        var slot = ""
        if let season { slot = episode.map { " S\(season)E\($0)" } ?? " S\(season)" }
        // A list command's direction decides whether dropping it loses anything: additive reconciliation
        // restores an add, but never re-removes what a remove was for.
        let verb = kind == .list ? (added ? "list add" : "list remove") : kind.rawValue
        return "\(verb) \(id.mediaType):\(id.id.rawValue)\(slot)"
    }
}
