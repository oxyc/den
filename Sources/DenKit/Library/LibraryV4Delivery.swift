import Foundation

/// The list removals the removals latch holds for an account, and the stamp approving exactly them writes (v4 §9).
public struct HeldRemovals: Equatable, Sendable {
    public let titles: [MediaIdentifier]
    /// The latest value stamp among them; nil when nothing is held.
    public let approval: WireStamp?

    public init(titles: [MediaIdentifier] = [], approval: WireStamp? = nil) {
        self.titles = titles
        self.approval = approval
    }
}

/// Tracker delivery on a v4 library (den-spec wire/library-v4.md §9): targets, decisions, settles and the fit of
/// each delivery document are den-core's; this owns the lease's compare-and-set, the provider requests, and the
/// compare-and-set of each delivery document.
extension LibraryLog {
    private struct Planned {
        let command: JSONValue
        let key: String
        let action: String
        let settled: JSONValue
    }

    // swiftlint:disable cyclomatic_complexity function_body_length
    /// One bounded pass for an account. False when it could not run or stopped early: no lease, a lease or receipt
    /// write lost to another device (the next pass decides again on what it reads), or a failure.
    public func deliverV4(provider: String, account: String, tracker: any WatchTracker,
                          device: String, now: Date = Date()) async -> Bool {
        guard wireMinimum == LibraryDocument.format, switchFailure == nil, tracker.id.rawValue == provider else {
            return false
        }
        let deliveryKey = rowKey("set:deliver:\(provider):\(account)")
        deliveryFollowUp.remove(deliveryKey)
        guard blocked.isEmpty else {
            DenLog.shared.notice(.library, "library v4: delivery paused — \(blocked.count) rows can't be read")
            return false
        }
        // After a generation change (the switch, a restore) a lease row may name this TV from before it: watch the new
        // store for ten minutes, then take the lease afresh (§11).
        let freshTake = awaitingGeneration
        if freshTake {
            guard let since = generationObservedAt else {
                generationObservedAt = now
                DenLog.shared.info(.library, "library v4: new store — delivery waits ten minutes before taking the lease")
                return false
            }
            guard now.timeIntervalSince(since) >= 10 * 60 else { return false }
        }
        guard var delivery = known[deliveryKey]?.row.settings, let since = Self.deliverySince(delivery) else { return false }
        let lease = delivery.values["lease"]?.value?.stringArrayValue ?? ["", "0"]
        let currentSeq = known[deliveryKey]?.seq ?? 0
        if let holder = lease.first, !holder.isEmpty, holder != device {
            if let observed = v3LeaseObservations[deliveryKey], observed.seq == currentSeq {
                guard now.timeIntervalSince(observed.at) >= 10 * 60 else { return false }
            } else {
                v3LeaseObservations[deliveryKey] = (currentSeq, now)
                return false
            }
        } else {
            v3LeaseObservations[deliveryKey] = nil
        }
        do {
            let sentKey = "\(provider):\(account)"
            removalsSent[sentKey] = removalsSent[sentKey, default: []].filter { now.timeIntervalSince($0) < 120 }
            let deliver: JSONValue = .object(["provider": .string(provider), "account": .string(account),
                                              "since": try SyncCore.value(since),
                                              "removals": try Self.deliveryRemovals(delivery),
                                              "unverified": Self.deliveryUnverified(delivery),
                                              "removals_sent": recentRemovals(sentKey, now: now)])
            let pending = try pendingTargets(deliver: deliver, now: now)
            // Nothing to send, settle or record: no lease is taken or renewed (v3 §6 asks a holder to renew while it
            // holds, not a device to hold while idle). One left to lapse is taken afresh by the next pass with work, and
            // a write here every pass moved the log's head every 25 s on a quiet library.
            guard !Self.isIdle(pending, row: delivery) else { return true }
            deliveryFollowUp.insert(deliveryKey)
            let counterKey = "delivery:\(provider):\(account)"
            var counter = deliveryCounter(counterKey)
            // A take's epoch exceeds the row's, every settle epoch read, and every epoch this device held (v3 §6).
            let leaseEpoch = lease.dropFirst().first.flatMap(Int.init) ?? 0
            let epoch = !freshTake && lease.first == device && leaseEpoch > 0
                ? leaseEpoch : 1 + Swift.max(leaseEpoch, pending.greatestEpoch, counter.epoch)
            if counter.epoch != epoch { counter = (epoch, 0) }
            // Past everything the row holds, so the lease and the latch it writes outrank what it read.
            var clock = HybridClock(device: device, last: delivery.newestStamp)
            delivery.values["lease"] = WireStamped(.stringArray([device, String(epoch)]), at: try clock.issue(now: now))
            guard try await writeV3Exact(.settings(delivery), basedOn: currentSeq) else {
                _ = await pull(); return false
            }
            if freshTake { try rememberGenerationObserved() }
            try await writeAccountState(deliveryKey, pending: pending, clock: &clock, now: now)
            let leaseSeq = known[deliveryKey]?.seq
            let snapshot = try await tracker.journalSnapshot()

            var plans: [String: [Planned]] = [:]
            func plan(document: String, key: String, command: JSONValue, outcome: JSONValue, builtFrom: JSONValue) throws {
                let entry = known[rowKey(document)]?.row.document?.body["entries"]?.object?[key]
                counter.n += 1
                let order: JSONValue = .array([.number(Double(epoch)), .number(Double(counter.n)), .string(device)])
                guard let settled = try SyncCore.settle(outcome: outcome, builtFrom: builtFrom, order: order,
                                                        entry: entry) else { return }
                plans[document, default: []].append(Planned(command: command, key: key,
                    action: outcome.object?["action"]?.string ?? "", settled: settled))
            }
            for command in pending.commands.prefix(100) {
                guard let fields = command.object, fields["removals_held"] != .bool(true),
                      let document = fields["document"]?.string, let key = fields["key"]?.string,
                      let builtFrom = fields["built_from"], let target = Self.target(document: document, key: key)
                else { continue }
                let outcome = try SyncCore.decide(command: command,
                                                  remote: Self.remote(snapshot, target: target, simkl: provider == "simkl"))
                guard let action = outcome.object?["action"]?.string, action != "hold", action != "superseded" else {
                    continue
                }
                try plan(document: document, key: key, command: command, outcome: outcome, builtFrom: builtFrom)
            }
            for silent in pending.settle {
                try plan(document: silent.document, key: silent.key, command: .null,
                         outcome: .object(["action": .string("acknowledge")]), builtFrom: silent.builtFrom)
            }

            for (name, planned) in plans.sorted(by: { $0.key < $1.key }) {
                // The lease is checked before each document's requests: another device that took it since this pass
                // began is the one delivering now, and a receipt's compare-and-set can't take back a sent request.
                guard await leaseStillHeld(deliveryKey, seq: leaseSeq) else {
                    try rememberDeliveryCounter(counterKey, counter)
                    return false
                }
                let k = rowKey(name)
                let stored = known[k]
                guard let identity = Self.identity(delivery: name) else { continue }
                // Fit before sending (§9): a command whose settle would not fit beside those before it is not sent.
                let fit = try SyncCore.deliveryWrite(document: stored?.row.document?.json, identity: identity,
                    commands: planned.map { .object(["key": .string($0.key), "settle": $0.settled]) })
                if fit.accepted < planned.count {
                    DenLog.shared.error(.library, "library v4: \(name) is full — \(planned.count - fit.accepted) "
                        + "commands held (receipt_full)")
                }
                var settled: [Planned] = []
                for item in planned.prefix(fit.accepted) {
                    if item.action == "send" {
                        guard let target = Self.target(document: name, key: item.key),
                              await Self.send(item.command, target: target, through: tracker) else { continue }
                        // The latch's 120-second window counts the list removals this holder sent (v3 §6).
                        if item.command.object?["kind"] == .string("list"), item.command.object?["added"] == .bool(false) {
                            removalsSent[sentKey, default: []].append(now)
                        }
                    }
                    settled.append(item)
                }
                guard !settled.isEmpty else { continue }
                let written = try SyncCore.deliveryWrite(document: stored?.row.document?.json, identity: identity,
                    commands: settled.map { .object(["key": .string($0.key), "settle": $0.settled]) })
                guard case .object(let body) = written.document else { throw SyncCore.Failure.protocolMismatch }
                // Discarded on a conflict, never merged: the next pass decides these targets again (§9 *Conflict*).
                guard try await writeV3Exact(.document(try LibraryDocument(body: body)), basedOn: stored?.seq ?? 0) else {
                    try rememberDeliveryCounter(counterKey, counter)
                    _ = await pull(); return false
                }
            }
            try rememberDeliveryCounter(counterKey, counter)
            return true
        } catch {
            if !(error is CancellationError) { DenLog.shared.error(.library, "Library v4 delivery failed: \(DenLog.errorClass(error))") }
            return false
        }
    }
    // swiftlint:enable cyclomatic_complexity function_body_length

    /// The holder keeps what den-core answered about the account on its `set:deliver` row (v4 §9 *Account
    /// settings*): the removals latch closed at den-core's `held`, and the `unverified` epochs when they changed. By
    /// compare-and-set; one that loses is decided again next pass.
    private func writeAccountState(_ k: String, pending: SyncCore.PendingV4, clock: inout HybridClock,
                                   now: Date) async throws {
        guard var row = known[k]?.row.settings else { return }
        let state = Self.accountState(pending, row: row)
        if let latch = state.latch {
            row.values["removals"] = WireStamped(.string(try Self.latchText(latch)), at: try clock.issue(now: now))
        }
        if let epochs = state.unverified {
            row.values["unverified"] = WireStamped(.intArray(epochs), at: try clock.issue(now: now))
        }
        guard state.latch != nil || state.unverified != nil else { return }
        if try await !writeV3Exact(.settings(row), basedOn: known[k]?.seq ?? 0) {
            DenLog.shared.notice(.library, "library v4: \(row.name)'s removals or unverified epochs lost a race — "
                + "decided again next pass")
        }
    }

    /// What den-core's answer changes on the account's row: the latch to write when it closes at a later `held`, the
    /// `unverified` epochs when they differ; nil for each that stays.
    private static func accountState(_ pending: SyncCore.PendingV4,
                                     row: SettingsRow) -> (latch: [String: JSONValue]?, unverified: [Int]?) {
        var latch: [String: JSONValue]?
        if let closing = pending.removals?.object?["held"], let closingAt = wireStamp(closing) {
            // Beside the stored approval, never over it: removals approved before this batch are still decided.
            var stored = deliveryRemovalsValue(row)?.object ?? [:]
            if stored["held"].flatMap(wireStamp).map({ $0 < closingAt }) ?? true {
                stored["held"] = closing
                latch = stored
            }
        }
        var unverified: [Int]?
        if let epochs = pending.unverified?.sorted() {
            var listed: [Int] = []
            if case .intArray(let current)? = row.values["unverified"]?.value { listed = current }
            if epochs != listed { unverified = epochs }
        }
        return (latch, unverified)
    }

    /// A pass with nothing to do: every command held by the removals latch, nothing to settle, and the account's row
    /// already saying what den-core says.
    static func isIdle(_ pending: SyncCore.PendingV4, row: SettingsRow) -> Bool {
        guard pending.settle.isEmpty,
              pending.commands.allSatisfy({ $0.object?["removals_held"] == .bool(true) }) else { return false }
        let state = accountState(pending, row: row)
        return state.latch == nil && state.unverified == nil
    }

    private static func deliveryRemovalsValue(_ row: SettingsRow) -> JSONValue? {
        do { return try deliveryRemovals(row) } catch { return nil }
    }

    private static func wireStamp(_ value: JSONValue) -> WireStamp? {
        do { return try JSONDecoder().decode(WireStamp.self, from: JSONEncoder().encode(value)) } catch { return nil }
    }

    /// The latch as its setting stores it: JSON with sorted keys, as den-core's merge writes it.
    private static func latchText(_ latch: [String: JSONValue]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(JSONValue.object(latch)), as: UTF8.self)
    }

    /// The list removals the latch holds for an account (v3 §6 `removals`), by title, and the stamp approving exactly
    /// them writes: what a person sees before approving.
    public func heldRemovals(provider: String, account: String, now: Date = Date()) -> HeldRemovals {
        guard wireMinimum >= LibraryDocument.format,
              let delivery = known[rowKey("set:deliver:\(provider):\(account)")]?.row.settings,
              let since = Self.deliverySince(delivery) else { return HeldRemovals() }
        do {
            let deliver: JSONValue = .object(["provider": .string(provider), "account": .string(account),
                                              "since": try SyncCore.value(since),
                                              "removals": try Self.deliveryRemovals(delivery),
                                              "unverified": Self.deliveryUnverified(delivery),
                                              "removals_sent": recentRemovals("\(provider):\(account)", now: now)])
            let pending = try pendingTargets(deliver: deliver, now: now)
            let titles = pending.commands.compactMap { command -> MediaIdentifier? in
                guard let fields = command.object, fields["removals_held"] == .bool(true),
                      let parts = fields["title"]?.string?.split(separator: ":"), parts.count == 3,
                      let type = MediaType(rawValue: String(parts[1])), let id = Int(parts[2]) else { return nil }
                return MediaIdentifier(id, type)
            }
            return HeldRemovals(titles: titles, approval: pending.approval.flatMap(Self.wireStamp))
        } catch {
            DenLog.shared.error(.library, "library v4: held removals couldn't be read: \(DenLog.errorClass(error))")
            return HeldRemovals()
        }
    }

    /// A person approved the held removals they were shown (v3 §6): `approved` set to `held.approval` — the latest
    /// stamp among them, never a fresh one, so a removal made after the list was shown is never approved unseen — beside
    /// the stored `held`, on the account's `set:deliver` row by compare-and-set. Any device's approval counts. False
    /// when another write got there first: the list is read again and shown again.
    public func approveRemovals(provider: String, account: String, _ held: HeldRemovals,
                                now: Date = Date()) async -> Bool {
        let k = rowKey("set:deliver:\(provider):\(account)")
        guard var row = known[k]?.row.settings, let approval = held.approval else { return false }
        do {
            var latch = Self.deliveryRemovalsValue(row)?.object ?? [:]
            latch["approved"] = try SyncCore.value(approval)
            var clock = HybridClock(device: device, last: row.newestStamp)
            row.values["removals"] = WireStamped(.string(try Self.latchText(latch)), at: try clock.issue(now: now))
            guard try await writeV3Exact(.settings(row), basedOn: known[k]?.seq ?? 0) else {
                _ = await pull()
                return false
            }
            DenLog.shared.notice(.library, "library v4: \(held.titles.count) held removals approved for \(provider)")
            return true
        } catch {
            DenLog.shared.error(.library, "library v4: the removals approval couldn't be written: \(DenLog.errorClass(error))")
            return false
        }
    }

    static let removalsSentPrefix = "removalsSent:"

    /// Per `provider:account`, when this holder sent list removals: the latch's 120-second window (v3 §6). Kept in the
    /// state table, so a relaunch inside the window still counts them, and carried across a generation change.
    var removalsSent: [String: [Date]] {
        get {
            var out: [String: [Date]] = [:]
            for (key, value) in table.all() where key.hasPrefix(Self.removalsSentPrefix) {
                out[String(key.dropFirst(Self.removalsSentPrefix.count))] = String(decoding: value, as: UTF8.self)
                    .split(separator: " ").compactMap { Double($0) }.map { Date(timeIntervalSince1970: $0 / 1000) }
            }
            return out
        }
        set {
            let put = newValue.filter { !$0.value.isEmpty }.map { account, sent in
                (key: Self.removalsSentPrefix + account,
                 value: Data(sent.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) }
                    .joined(separator: " ").utf8))
            }
            let gone = table.all().keys.filter {
                $0.hasPrefix(Self.removalsSentPrefix) && newValue[String($0.dropFirst(Self.removalsSentPrefix.count)),
                                                                   default: []].isEmpty
            }
            do { try table.apply(put: put, delete: Array(gone)) } catch {
                DenLog.shared.error(.library, "library v4: the list removals sent couldn't be kept: \(DenLog.errorClass(error))")
            }
        }
    }

    /// `pending_targets_v4` over the documents den-core holds (`HeldDocuments.pending`), and an answer kept beside what
    /// it was asked: the household sync's delivery pass and the held removals Settings shows read the same documents,
    /// and a quiet later pass asks nothing again. Time invalidates the answer when a stamp or play more than a day ahead
    /// stops being so (`reconsider_at`), or when the clock steps back before the answer was made; the delivery value
    /// itself changes when a recently sent removal crosses its 120-second edge.
    private func pendingTargets(deliver: JSONValue, now: Date) throws -> SyncCore.PendingV4 {
        if let last = lastPending, last.revision == documentsRevision, last.deliver == deliver,
           now >= last.evaluatedAt, last.validUntil.map({ now < $0 }) ?? true {
            return last.pending
        }
        let facts = String(decoding: try JSONEncoder().encode(deliver), as: UTF8.self)
        let pending = try held.pending(deliver: facts, now: now)
        lastPending = PendingAnswer(revision: documentsRevision, deliver: deliver, evaluatedAt: now,
                                    validUntil: held.reconsiderAt(now: now), pending: pending)
        return pending
    }

    /// The account's list removals sent in the last 120 s, as den-core takes them (`removals_sent`, ms). A send after
    /// `now` — the wall clock stepped back since — still counts, passed as `now`, since den-core counts none later.
    private func recentRemovals(_ sentKey: String, now: Date) -> JSONValue {
        .array(removalsSent[sentKey, default: []].filter { now.timeIntervalSince($0) < 120 }
            .map { SyncCore.milliseconds(Swift.min($0, now)) })
    }

    /// Whether the lease row is still the one this pass wrote: read to the log's head, the row unchanged since.
    private func leaseStillHeld(_ deliveryKey: String, seq: Int?) async -> Bool {
        _ = await pull()
        guard let seq, known[deliveryKey]?.seq == seq else {
            DenLog.shared.notice(.library, "library v4: the lease changed during a delivery pass — stopping it")
            return false
        }
        return true
    }

    /// The new generation has been watched and its lease taken afresh.
    private func rememberGenerationObserved() throws {
        try table.apply(put: [], delete: [Self.awaitingGenerationKey])
        awaitingGeneration = false
        generationObservedAt = nil
    }

    /// The epoch this device last settled under for an account, and how many settles it made in it — the `n` of a
    /// settle order, which must never repeat within an epoch (v3 §6).
    private func deliveryCounter(_ key: String) -> (epoch: Int, n: Int) {
        deliveryCounters[key] ?? (0, 0)
    }

    private func rememberDeliveryCounter(_ key: String, _ counter: (epoch: Int, n: Int)) throws {
        try table.apply(put: [(key: Self.counterPrefix + key, value: Data("\(counter.epoch) \(counter.n)".utf8))])
        deliveryCounters[key] = counter
    }

    static func counter(_ data: Data) -> (epoch: Int, n: Int)? {
        let parts = String(decoding: data, as: UTF8.self).split(separator: " ").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// The account's removals latch (v4 §9): absent, or `{"approved", "held"}` stamps kept as JSON in a string like
    /// `since`. A value that isn't JSON goes to den-core as the bare string, which it reads as a closed latch with no
    /// approval: the safety latch fails closed.
    static func deliveryRemovals(_ row: SettingsRow) throws -> JSONValue {
        guard case .string(let encoded)? = row.values["removals"]?.value else { return .null }
        do { return try JSONValue.parse(Data(encoded.utf8)) } catch {
            DenLog.shared.error(.library, "library v4: \(row.name)'s removals latch is malformed — read as closed: \(DenLog.errorClass(error))")
            return .string(encoded)
        }
    }

    /// The settle epochs whose receipts are unverified (v3 §6), re-sent rather than trusted.
    static func deliveryUnverified(_ row: SettingsRow) -> JSONValue {
        guard case .intArray(let epochs)? = row.values["unverified"]?.value else { return .array([]) }
        return .array(epochs.map { .number(Double($0)) })
    }

    /// `dlv:<provider>:<account>:<type>:<id>[:<season>]` as the identity a first `delivery_write` starts it from.
    static func identity(delivery name: String) -> JSONValue? {
        let parts = name.split(separator: ":").map(String.init)
        guard parts.count == 5 || parts.count == 6, parts[0] == "dlv", let id = Double(parts[4]) else { return nil }
        var identity: [String: JSONValue] = [
            "provider": .string(parts[1]), "account": .string(parts[2]),
            "title": .object(["type": .string(parts[3]), "id": .number(id)]),
        ]
        if parts.count == 6, let season = Double(parts[5]) { identity["season"] = .number(season) }
        return .object(identity)
    }

    /// What a provider request names for a delivery document's target: a season document's key is its episode.
    static func target(document name: String, key: String) -> [String: JSONValue]? {
        guard case .object(let identity)? = identity(delivery: name),
              let title = identity["title"]?.object else { return nil }
        var target: [String: JSONValue] = ["media": title["type"] ?? .null, "id": title["id"] ?? .null]
        if let season = identity["season"] {
            guard let episode = Double(key) else { return nil }
            target["season"] = season
            target["episode_number"] = .number(episode)
        }
        return target
    }
}
