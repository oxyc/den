import Foundation

struct OpenedLibraryPage {
    var rows: [(String, LibraryLog.Known)] = []
    var blocking: [(String, String?)] = []
    var preV4 = false
    var profileDirectory: ProfileDirectoryUpdate?
    /// The newest approval document of each Kid on this page.
    var approvals: [String: KidApprovalUpdate] = [:]
}

/// The library's format as this build reads it (den-spec wire/library-v4.md §10, §13).
public struct LibraryFormat: Equatable, Sendable {
    /// The library's wire minimum.
    public var version: Int
    /// The library holds what only a newer build reads: a minimum above 4, a newer framing or a newer document.
    public var updateRequired: Bool
    /// Why the library is read-only; a pre-v4 restore is refused with recovery instructions.
    public var switchFailure: String?
    /// A key reset on another device moved the library away: this TV pairs again to reach it.
    public var moved: Bool
    /// Rows can't be read and the compaction guard refused to remove them, so no device delivers (§4).
    public var deliveryPaused: Bool
    /// An exclusive profile migration owns the household mutation lock. Reads/playback may continue.
    public var profileSetupInProgress: Bool
    /// den-edge holds no log for this library and won't start one for this TV (`403 new_libraries_closed`): nothing
    /// this TV saves reaches its other devices until it joins the household's library.
    public var startRefused: Bool

    public init(version: Int, updateRequired: Bool = false, switchFailure: String? = nil, moved: Bool = false,
                deliveryPaused: Bool = false,
                profileSetupInProgress: Bool = false, startRefused: Bool = false) {
        self.version = version
        self.updateRequired = updateRequired
        self.switchFailure = switchFailure
        self.moved = moved
        self.deliveryPaused = deliveryPaused
        self.profileSetupInProgress = profileSetupInProgress
        self.startRefused = startRefused
    }
}

extension LibraryLog {
    /// The library's format as this build reads it (§10, §13).
    public var format: LibraryFormat { format(instanceWire: LibraryDocument.format) }

    /// The format as read by an instance speaking `instanceWire`. A profile-aware household instance speaks wire 5,
    /// which is the v4 row format plus the profile directory, so a wire-5 minimum is not newer than it reads.
    public func format(instanceWire: Int) -> LibraryFormat {
        LibraryFormat(version: wireMinimum,
                      updateRequired: updateRequired
                          || wireMinimum > max(LibraryDocument.format, instanceWire)
                          || blocked.values.contains { $0.hasPrefix(Self.newerReason) }
                          || known.values.contains { $0.row.document?.isNewer == true },
                      switchFailure: switchFailure, moved: moved,
                      deliveryPaused: compactionRefused != nil && !unreadableKeys.isEmpty,
                      profileSetupInProgress: profileSetupInProgress,
                      // Shown from the refusal until a pull finds the log, through the waits between attempts.
                      startRefused: startRefusedAt != nil)
    }

    /// Rows that can't be attributed to a name (§4 *Unreadable rows*), as against those of a newer framing.
    var unreadableKeys: Set<String> {
        Set(blocked.filter { !$0.value.hasPrefix(Self.newerReason) }.keys)
    }

    /// The `blocked` reason of a row of a newer framing.
    static let newerReason = "newer:"

    /// What the state table keeps for v4 besides rows: blocked rows, a restore refusal, delivery counters, and the
    /// episode edits den-core already decided.
    struct V4State {
        var blocked: [String: String] = [:]
        var switchFailure: String?
        var counters: [String: (epoch: Int, n: Int)] = [:]
        var decided: [String: Int64] = [:]
    }

    static func v4State(in stored: [String: Data]) -> V4State {
        var state = V4State(switchFailure: stored[switchFailureKey].map { String(decoding: $0, as: UTF8.self) })
        for (key, value) in stored {
            if key.hasPrefix(blockedPrefix) {
                state.blocked[String(key.dropFirst(blockedPrefix.count))] = String(decoding: value, as: UTF8.self)
            } else if key.hasPrefix(counterPrefix) {
                state.counters[String(key.dropFirst(counterPrefix.count))] = counter(value)
            } else if key.hasPrefix(decidedPrefix), let at = Int64(String(decoding: value, as: UTF8.self)) {
                state.decided[String(key.dropFirst(decidedPrefix.count))] = at
            }
        }
        return state
    }

    /// Mark rows unreadable or newer (a reason), or readable again (nil).
    func rememberBlocked(_ changes: [(String, String?)]) throws {
        guard !changes.isEmpty else { return }
        var put: [(key: String, value: Data)] = []
        var delete: [String] = []
        for (k, reason) in changes {
            blocked[k] = reason
            if let reason { put.append((key: Self.blockedPrefix + k, value: Data(reason.utf8))) } else {
                delete.append(Self.blockedPrefix + k)
            }
        }
        try table.apply(put: put, delete: delete)
    }

    func rememberSwitchFailure(_ failure: String?) throws {
        switchFailure = failure
        if let failure {
            try table.apply(put: [(key: Self.switchFailureKey, value: Data(failure.utf8))])
        } else {
            try table.apply(put: [], delete: [Self.switchFailureKey])
        }
    }

    // swiftlint:disable cyclomatic_complexity
    /// Open a page of log entries: the rows this build reads, and the keys to block or unblock (§4). Each case has
    /// a distinct retention policy; keeping the switch together makes omissions visible.
    func open(_ entries: [LibraryLogClient.Entry]) -> OpenedLibraryPage {
        var page = OpenedLibraryPage()
        rowsDecoded += entries.count
        for entry in entries {
            switch LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys, held: held,
                                           restore: { restoreHeld($0) }) {
            case .row(let row):
                if row.isLegacy {
                    page.preV4 = true
                    continue
                }
                page.rows.append((entry.k, Known(seq: entry.seq, row: believable(row, seq: entry.seq))))
                if blocked[entry.k] != nil { page.blocking.append((entry.k, nil)) }
            case .profileDirectory(let directory):
                if page.profileDirectory.map({ entry.seq > $0.seq }) ?? true {
                    page.profileDirectory = ProfileDirectoryUpdate(seq: entry.seq, v: entry.v, state: .valid(directory))
                }
                if blocked[entry.k] != nil { page.blocking.append((entry.k, nil)) }
            case .invalidProfileDirectory:
                if page.profileDirectory.map({ entry.seq > $0.seq }) ?? true {
                    page.profileDirectory = ProfileDirectoryUpdate(seq: entry.seq, v: entry.v, state: .invalid)
                }
                if blocked[entry.k] != nil { page.blocking.append((entry.k, nil)) }
            case .kidTitleApprovals(let kid, let document):
                if entry.seq > (page.approvals[kid]?.seq ?? 0) {
                    page.approvals[kid] = KidApprovalUpdate(seq: entry.seq, v: entry.v, document: document)
                }
                if blocked[entry.k] != nil { page.blocking.append((entry.k, nil)) }
            case .other(let kind):
                DenLog.shared.info(.library, "library log: row \(entry.seq) is a \(kind) row this build doesn't know — kept")
            case .newer(let reason):
                DenLog.shared.error(.library, "library log: row \(entry.seq) is of a newer framing (\(reason)) — "
                    + "Library update required")
                page.blocking.append((entry.k, Self.newerReason + reason))
            case .unreadable(let reason):
                DenLog.shared.error(.library, "library log: row \(entry.seq) \(entry.k) is unreadable (\(reason)) — "
                    + "delivery paused while it remains")
                page.blocking.append((entry.k, reason))
            }
        }
        return page
    }
    // swiftlint:enable cyclomatic_complexity

    /// Hold the version of `name` this log remembers, or none: a write or a read that is not the log's left den-core
    /// holding another.
    func restoreHeld(_ name: String) {
        guard let document = known[rowKey(name)]?.row.document else {
            held.remove(name)
            return
        }
        do {
            if !held.upsert([try document.jsonText()]).isEmpty { held.remove(name) }
        } catch {
            DenLog.shared.error(.library, "library v4: held document outcome=restore_failed")
            held.remove(name)
        }
    }

    // MARK: Writes (§8)

    /// Each genuine local episode edit as den-core's `apply_write` on its season document, every season's in one batch
    /// on the documents den-core holds (`HeldDocuments.applyBatch`). A season's writes apply in order to the document
    /// they produce, so one season costs one staged document however many of its episodes changed.
    ///
    /// The episode store holds every episode this TV has heard of, most of them projected from the season documents
    /// themselves and stamped with the document's own time — which is no time at all for a tracker import (`[0, c, ""]`).
    /// Those are not edits. Only an edit stamped later than anything the register and its resets hold is one
    /// (`if_newer`), and an edit den-core wrote nothing for is remembered, so it is asked about once, not on every push.
    func stageV4(_ states: [EpisodeState], into pending: inout [String: WireRow]) {
        episodeStatesStaged += states.count
        let seasons = Dictionary(grouping: states) { SeasonKey(series: $0.series.id.rawValue, season: $0.season) }
        var writes: [StagedWrite] = []
        var derived: [String: StageInputs] = [:]
        let stamped = String(decoding: (try? JSONEncoder().encode(device)) ?? Data(#""""#.utf8), as: UTF8.self)
        for (coordinate, states) in seasons {
            let titleKey = rowKey("title:tv:\(coordinate.series)")
            let seasonKey = rowKey("season:tv:\(coordinate.series):\(coordinate.season)")
            let title = (pending[titleKey] ?? known[titleKey]?.row)?.document
            let inputs = StageInputs(states: states, title: title, seen: known[seasonKey]?.row)
            guard unchangedStages[seasonKey] != inputs else { continue }
            stagesDerived += 1
            derived[seasonKey] = inputs
            guard known[seasonKey]?.row.document?.isNewer != true, title?.isNewer != true else { continue }
            for state in states.sorted(by: { $0.episode < $1.episode }) {
                let key = "\(coordinate):\(state.episode)"
                guard let staged = Self.episodeOp(for: state, device: stamped), staged.at > 0,
                      staged.at > decidedEdits[key] ?? 0 else { continue }
                writes.append(StagedWrite(op: staged.op, decided: key, at: staged.at,
                                          diagnostic: staged.diagnostic))
            }
        }
        let outcomes = applyStaged(writes, into: &pending)
        episodeWritesAsked += outcomes.filter { $0 != Self.notNewer }.count
        // A season staged here, once den-edge takes it, is what the log remembers: derived again over it, its states
        // are each in the document or decided, so it stages nothing. A write that doesn't land leaves another row.
        for (seasonKey, var inputs) in derived {
            if let written = pending[seasonKey] { inputs.seen = written }
            unchangedStages[seasonKey] = inputs
        }
    }

    /// One §8 write staged on the held documents, as JSON, with the edit it stands for: its key in `decidedEdits` and its
    /// time.
    struct StagedWrite {
        var op: String
        var decided: String
        var at: Int64
        var diagnostic: UInt8
    }

    static func filmWriteDiagnostic(_ kind: String?) -> UInt8 {
        switch kind {
        case "progress": 11
        case "mark_watched": 12
        case "unwatch": 13
        case "watchlist_remove": 14
        case "title": 15
        default: 10
        }
    }

    static func writeDiagnosticFields(_ code: UInt8) -> StaticString {
        switch code {
        case 1: "domain=episode operation=progress"
        case 2: "domain=episode operation=mark_watched"
        case 3: "domain=episode operation=unwatch"
        case 11: "domain=film operation=progress"
        case 12: "domain=film operation=mark_watched"
        case 13: "domain=film operation=unwatch"
        case 14: "domain=film operation=watchlist_remove"
        case 15: "domain=film operation=title"
        case 10: "domain=film operation=unknown"
        default: "domain=episode operation=unknown"
        }
    }

    struct EpisodeStagedOp {
        var op: String
        var at: Int64
        var diagnostic: UInt8
    }

    static let notNewer = "not_newer"

    /// Apply `writes` in order on the held documents as one batch, and stage each document they changed: its plaintext
    /// as den-core encoded it, sealed as it is. A write den-core wrote nothing for, or refused, is remembered
    /// (`rememberDecided`); one no later than what its register holds (`not_newer`) is not an edit. Returns each write's
    /// outcome, empty when the batch could not be applied.
    func applyStaged(_ writes: [StagedWrite], into pending: inout [String: WireRow]) -> [String] {
        holdComposed()
        guard !writes.isEmpty else { return [] }
        let applied: HeldDocuments.Applied
        do {
            applied = try held.applyBatch("[" + writes.map(\.op).joined(separator: ",") + "]", now: Date())
        } catch {
            DenLog.shared.error(.library,
                                "library v4: local write batch outcome=apply_failed count=\(writes.count)")
            return []
        }
        for (write, outcome) in zip(writes, applied.outcomes) {
            switch outcome {
            case "changed", Self.notNewer: continue
            case "unchanged": rememberDecided(write.decided, at: write.at, write: write, refused: false)
            default: rememberDecided(write.decided, at: write.at, write: write, refused: true)
            }
        }
        if !applied.tooLarge.isEmpty {
            DenLog.shared.error(.library,
                                "library v4: document outcome=too_large count=\(applied.tooLarge.count)")
        }
        for (name, plaintext) in applied.documents {
            guard let text = held.text(name) else { continue }
            let k = rowKey(name)
            staged.insert(name)
            unchangedStages[k] = nil
            pending[k] = .document(LibraryDocument(name: name, text: text, plaintext: plaintext))
        }
        return applied.outcomes
    }

    /// A §8 write as write-back replays it (§11): `{target, write}`, as JSON.
    static func op(_ write: [String: JSONValue], target: WireTitle) throws -> String {
        let op: JSONValue = .object([
            "target": .object(["type": .string(target.type.rawValue), "id": .number(Double(target.id))]),
            "write": .object(write),
        ])
        return String(decoding: try op.serialized(), as: UTF8.self)
    }

    /// Remember an edit den-core wrote nothing for. Durable identity and time remain local; diagnostics get only
    /// closed classes, never the media key, coordinates, timestamp, or an unbounded core response.
    func rememberDecided(_ key: String, at: Int64, write: StagedWrite, refused: Bool,
                         logger: DenLog = .shared) {
        if refused {
            logger.error(.library, "library v4: write \(Self.writeDiagnosticFields(write.diagnostic)) "
                + "outcome=core_refused — not sent again; local state kept")
        }
        decidedEdits[key] = at
        do {
            try table.apply(put: [(key: Self.decidedPrefix + key, value: Data(String(at).utf8))])
        } catch {
            logger.error(.library,
                         "library v4: decided write outcome=persistence_failed — may be reconsidered after restart")
        }
    }

    private struct SeasonKey: Hashable, CustomStringConvertible {
        let series: Int
        let season: Int
        var description: String { "season:tv:\(series):\(season)" }
    }

    /// The §8 write a local episode state stands for, as an `if_newer` op's JSON, with the time it was made; nil for a
    /// state with neither a position nor an un-watch. Written as text: a relaunch asks about every episode, 8,000 writes,
    /// which `JSONEncoder` took 55-65 ms and `JSONSerialization` about 50 ms to write. `device` is already JSON.
    static func episodeOp(for state: EpisodeState, device: String) -> EpisodeStagedOp? {
        func number(_ value: Double) -> String? {
            guard value.isFinite else { return nil }
            return value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : "\(value)"
        }
        let coordinate = "[\(state.season),\(state.episode)]"
        let write: String
        let at: Int64
        let diagnostic: UInt8
        if let unwatched = state.unwatchedAt, state.progressAt.map({ unwatched >= $0 }) ?? true {
            at = TitleRow.milliseconds(unwatched)
            diagnostic = 3
            write = #"{"kind":"unwatch","episodes":[\#(coordinate)],"at":[\#(at),0,\#(device)]}"#
        } else {
            guard let value = state.progress, let progressAt = state.progressAt else { return nil }
            at = TitleRow.milliseconds(progressAt)
            if value >= LibraryRecord.watchedThreshold {
                diagnostic = 2
                write = #"{"kind":"mark_watched","episodes":[\#(coordinate)],"at":[\#(at),0,\#(device)]}"#
            } else {
                diagnostic = 1
                guard let fraction = number(value) else { return nil }
                var fields = #""kind":"progress","episode":\#(coordinate),"value":\#(fraction),"at":[\#(at),0,\#(device)]"#
                if let seconds = state.seconds.flatMap(number) { fields += #","seconds":\#(seconds)"# }
                // Without it every reader infers movement from successive positions, and a pause reads as playing.
                if let playing = state.playing { fields += #","playing":\#(playing)"# }
                write = "{" + fields + "}"
            }
        }
        let target = #"{"type":"tv","id":\#(state.series.id.rawValue)}"#
        return EpisodeStagedOp(
            op: #"{"target":\#(target),"write":\#(write),"if_newer":true}"#,
            at: at,
            diagnostic: diagnostic
        )
    }
}
