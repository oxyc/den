import CryptoKit
import Foundation

/// What a move of the library to another key carries (den-spec wire/library-v4.md §12): a key reset, or
/// joining another library.
public struct LibraryMove: Sendable {
    /// Every document and settings row, decoded, to be sealed again under the destination's names.
    var rows: [WireRow]
    /// Each newer-format document's plaintext, by name: carried as it is, since this build can't re-encode it.
    var kept: [String: Data]
    /// The head and generation the library was read at.
    var head: Int
    var generation: String

    /// A legacy single-library reset must not carry this control row alone: profile-aware rotation replaces the
    /// household and every live profile key as one compound operation.
    public var hasProfileDirectory: Bool { kept["profiles"] != nil }
}

/// Why a move did not start: a row only a newer build can carry, or a library that can't be read or moved now.
public enum LibraryMoveRefusal: Error, Equatable, Sendable {
    case updateRequired
    case unavailable
}

/// How the end of a move went for the library it left (`endMoved`).
public enum LibraryMoveEnd: Equatable, Sendable {
    /// Deleted, by this move.
    case deleted
    /// Written to after the move read it: copy again first.
    case changed
    /// Still there, and fenced against a late `DELETE`: the destination can go.
    case failed
    /// Another device's reset deleted it, naming its own successor: the destination is a copy nobody needs.
    case lost
    /// Deleted, naming no successor, so whose move it was can't be told: the destination stays.
    case lostUnnamed
    /// den-edge can't say yet: the destination stays, and the pending move settles later.
    case unknown
}

/// Where a library stands on den-edge.
public enum LibraryStanding: Equatable, Sendable {
    case live(head: Int, generation: String?)
    /// Deleted by a key reset; `successor` is the tag of the library it moved to (`successorTag`), when den-edge
    /// recorded one.
    case moved(successor: String?)
}

extension LibraryMoveEnd {
    /// A `410`'s successor read against `tag`: no successor is never ours (it may be a marker den-edge couldn't read).
    public init(movedTo successor: String?, tag: String) {
        guard let successor else { self = .lostUnnamed; return }
        self = successor == tag ? .deleted : .lost
    }
}

extension LibraryLog {
    /// Library v4 §12: what moving this library to another key carries, read from den-edge to its head. Every document
    /// and settings row, decoded; a newer-format document as its plaintext. A row whose name this build can't rebuild —
    /// a newer framing, or a kind it doesn't know — refuses the move, and so do v2/v3 rows the switch has yet to
    /// convert. An unreadable row stays behind: it can't be attributed to a name, and §4 removes it anyway.
    /// `set:recovery` stays too: a recovery code wraps the old key (recovery-code §9). `set:devices` keeps only
    /// `device`, the one moving it: every other device is cut off, and lists itself again once it pairs back in.
    /// `format` is the minimum the library sits at: 4 for an ordinary library, 5 for a profile-aware household
    /// (profiles-v1 §9.1 moves it with the same rows).
    public func moving(device: String, format: Int = LibraryDocument.format) async
        -> Result<LibraryMove, LibraryMoveRefusal> {
        guard !updateRequestBlocked, wireMinimum == format, switchFailure == nil, !moved else {
            if updateRequestBlocked { return .failure(.updateRequired) }
            return .failure(wireMinimum > format ? .updateRequired : .unavailable)
        }
        var move = LibraryMove(rows: [], kept: [:], head: 0, generation: "0")
        var since = 0
        var read: String??
        do {
            while true {
                let page = try await client.changes(since: since, generation: generation ?? "0")
                guard !page.missing, read == nil || read == .some(page.generation) else { return .failure(.unavailable) }
                read = .some(page.generation)
                for entry in page.entries {
                    if let refusal = try take(entry, into: &move, device: device) { return .failure(refusal) }
                }
                move.head = page.head
                guard page.more, let last = page.entries.last else { break }
                since = last.seq
            }
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            return .failure(.updateRequired)
        } catch {
            DenLog.shared.error(.library, "library move: the library couldn't be read: \(DenLog.errorClass(error))")
            return .failure(.unavailable)
        }
        move.generation = read.flatMap { $0 } ?? "0"
        return .success(move)
    }

    /// One stored row into `move`, or why it refuses the move.
    private func take(_ entry: LibraryLogClient.Entry, into move: inout LibraryMove,
                      device: String) throws -> LibraryMoveRefusal? {
        switch LibraryWire.openEntry(k: entry.k, v: entry.v, keys: keys) {
        case .row(let row):
            guard !row.isLegacy else { return .unavailable }
            if let document = row.document, document.isNewer {
                move.kept[document.name] = try LibraryWire.open(k: entry.k, v: entry.v, keys: keys)
            } else if let carried = Self.carried(row, device: device) {
                move.rows.append(carried)
            }
        // Swift 6 requires the wildcard here; SwiftLint otherwise prefers the shorthand.
        // swiftlint:disable:next empty_enum_arguments
        case .profileDirectory(_):
            move.kept["profiles"] = try LibraryWire.open(k: entry.k, v: entry.v, keys: keys)
        case .invalidProfileDirectory, .kidTitleApprovals, .other, .newer:
            DenLog.shared.notice(.library, "library move: row \(entry.seq) can't be moved by this build")
            return .updateRequired
        case .unreadable(let reason):
            DenLog.shared.notice(.library, "library move: unreadable row \(entry.seq) stays behind (\(reason))")
        }
        return nil
    }

    /// A row as a move carries it, or nil for one it leaves behind.
    private static func carried(_ row: WireRow, device: String) -> WireRow? {
        guard var settings = row.settings else { return row }
        if settings.name == "recovery" { return nil }
        // Assistants (den-spec assistant-v1 §10): the drop-box keys stay behind, and every grant and read record goes
        // across revoked, so what a shut-out device knew of them opens nothing and Settings still shows who was
        // connected.
        if settings.name == "assistant" { return nil }
        if [LibraryLog.assistantGrantsRow, LibraryLog.assistantReadRow, LibraryLog.assistantPlayRow]
            .contains(settings.name) {
            let now = Date()
            var revoked: [String: WireStamped<ConfigValue?>] = [:]
            for (grant, stamped) in settings.values {
                guard let tagged = stamped.value else { continue }
                do {
                    revoked[grant] = WireStamped(try SyncCore.assistantRevoke(grant: grant, value: tagged, now: now),
                                                 at: stamped.at)
                } catch {
                    // Never carried live: one that can't be revoked is left behind.
                    DenLog.shared.error(.library, "library move: an assistant connection couldn't be revoked: \(DenLog.errorClass(error))")
                }
            }
            settings.values = revoked
        }
        if settings.name == "devices" { settings.values = settings.values.filter { $0.key.hasPrefix("\(device).") } }
        return .settings(settings)
    }

    /// The rows of a move written here (§12): each sealed under this library's name for it and merged with this
    /// library's version of that name. Over 256 KiB merged, this library's version stands (§11). A newer-format
    /// document goes as its plaintext, and never over a version already here. A new library's first write starts it at
    /// minimum 4, naming the library it moves from (this log's client's `member`). True when every row is here.
    public func takeMoved(_ move: LibraryMove, format: Int = LibraryDocument.format) async -> Bool {
        _ = await pull()
        guard !moved, !updateRequestBlocked else { return false }
        var incoming = Incoming(
            rows: Dictionary(move.rows.map { (rowKey($0.name), $0) }, uniquingKeysWith: { first, _ in first }),
            kept: Dictionary(move.kept.map { (rowKey($0.key), (name: $0.key, plaintext: $0.value)) },
                             uniquingKeysWith: { first, _ in first }),
            held: known.mapValues { (seq: $0.seq, row: $0.row) })
        do {
            for _ in 0..<3 where !incoming.isEmpty {
                for batch in try LibraryLogClient.rewriteBatches(try writes(for: &incoming)) {
                    guard try await send(batch, taking: &incoming, format: format) else { return false }
                }
            }
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            DenLog.shared.error(.library, "library log requires a newer wire; library move stopped")
            return false
        } catch {
            DenLog.shared.error(.library, "library move: the rows couldn't be written: \(DenLog.errorClass(error))")
            return false
        }
        // The connections the move carried revoked go into this device's revoked set (assistant-v1 §10).
        if incoming.isEmpty {
            _ = await pull()
            _ = await assistantRows(now: Date())
        }
        return incoming.isEmpty
    }

    /// What a move still has to write here, and this library's version of each name as last seen.
    private struct Incoming {
        var rows: [String: WireRow]
        var kept: [String: (name: String, plaintext: Data)]
        var held: [String: (seq: Int, row: WireRow)]
        /// This round's rows as sent, by key: held as written once applied, so a later round sends only what changed.
        var sent: [String: WireRow] = [:]
        var isEmpty: Bool { rows.isEmpty && kept.isEmpty }
    }

    /// One round's writes: each row merged over this library's version, a newer document only where there is none.
    /// Rows with nothing left to write are done.
    private func writes(for incoming: inout Incoming) throws -> [LibraryLogClient.Write] {
        var writes: [LibraryLogClient.Write] = []
        for (k, ours) in incoming.rows {
            let theirs = incoming.held[k]
            let row = theirs?.row.document?.isNewer == true
                ? theirs?.row : try theirs.flatMap { try WireRow.merge($0.row, ours) } ?? ours
            guard let row, row != theirs?.row else { incoming.rows[k] = nil; continue }
            do {
                writes.append(.init(k: k, base: theirs?.seq ?? 0, v: try LibraryWire.seal(row, keys: keys).v))
                incoming.sent[k] = row
            } catch LibraryWire.WireError.tooLarge(let name) {
                DenLog.shared.error(.library, "library move: \(name) is too large merged — the destination's stands")
                incoming.rows[k] = nil
            }
        }
        for (k, document) in incoming.kept {
            guard incoming.held[k] == nil else { incoming.kept[k] = nil; continue }
            writes.append(.init(k: k, base: 0, v: try LibraryWire.seal(document.plaintext, name: document.name,
                                                                     keys: keys).v))
        }
        return writes
    }

    /// One batch of a move: applied rows are done, and another version found here is merged onto next round. False
    /// when a conflict can't be read.
    private func send(_ batch: [LibraryLogClient.Write], taking incoming: inout Incoming,
                      format: Int) async throws -> Bool {
        let result = try await client.batch(batch, generation: generation ?? "0", wireMinimum: format)
        try rememberWireMinimum(result.wireMinimum)
        _ = try adopt(result.generation)
        for applied in result.applied {
            if let row = incoming.sent[applied.k] { incoming.held[applied.k] = (applied.seq, row) }
            incoming.rows[applied.k] = nil
            incoming.kept[applied.k] = nil
        }
        for conflict in result.conflicts {
            guard conflict.omitted != true, let v = conflict.v,
                  case .row(let theirs) = LibraryWire.openEntry(k: conflict.k, v: v, keys: keys) else { return false }
            incoming.held[conflict.k] = (conflict.seq, theirs)
        }
        return true
    }

    /// The end of a move away from this library to the library `successor` (§12, v2 §1 step 3): deleted on den-edge,
    /// which retires its id, so a device still holding its key gets `410 library_moved`. Only through the head the move
    /// copied, naming the successor's tag, which a den-edge that knows them checks and records. Only a `200`, or
    /// den-edge naming this move's tag, is `deleted`; an answer that might have come after the library was retired is
    /// never taken as a failure without asking den-edge where it stands.
    public func endMoved(_ move: LibraryMove, successor: String) async -> LibraryMoveEnd {
        guard !updateRequestBlocked else { return .failed }
        let tag = Self.successorTag(successor)
        switch await standing() {
        case nil: return .failed
        case .moved(let named)?: return LibraryMoveEnd(movedTo: named, tag: tag)
        case .live(let head, let generation)?:
            guard head == move.head, (generation ?? "0") == move.generation else { return .changed }
        }
        do {
            try await client.end(base: move.head, successor: tag, generation: move.generation)
            return .deleted
        } catch LibraryLogClient.LogError.headChanged {
            return .changed
        } catch LibraryLogClient.LogError.generationChanged {
            return .changed
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            return .failed
        } catch {
            // Any other answer, or none, may have come after den-edge retired the library: what it says now decides.
            DenLog.shared.notice(.library, "library move: the DELETE answered \(DenLog.errorClass(error)) — asking where the library stands")
            return await afterUnexpected(tag: tag)
        }
    }

    /// A `DELETE` whose answer was lost or unexpected: whether it landed, as den-edge says now. A library still live is
    /// fenced first, since a `DELETE` held somewhere on the way could still land.
    private func afterUnexpected(tag: String) async -> LibraryMoveEnd {
        switch await standing() {
        case nil: return .unknown
        case .moved(let named)?: return LibraryMoveEnd(movedTo: named, tag: tag)
        case .live?: return await fence() ? .failed : .unknown
        }
    }

    /// A write that moves this library's head on — this device's `set:devices` entry stamped again — so that a key
    /// reset's `DELETE` still on its way is refused (`head_changed`). False when it couldn't be written.
    public func fence(now: Date = Date()) async -> Bool {
        guard !updateRequestBlocked else { return false }
        let k = rowKey("set:devices")
        for _ in 0..<3 {
            _ = await pull()
            var row = known[k]?.row.settings ?? SettingsRow(schema: 2, name: "devices", values: [:])
            let ms = TitleRow.milliseconds(now)
            row.values["\(device).seen"] = WireStamped(.int(Int(ms)), at: WireStamp(t: ms, c: 0, d: device))
            do {
                if try await writeV3Exact(.settings(row), basedOn: known[k]?.seq ?? 0) { return true }
            } catch {
                DenLog.shared.error(.library, "library move: the old library couldn't be fenced: \(DenLog.errorClass(error))")
                return false
            }
        }
        return false
    }

    /// What a key reset's `DELETE` names as its successor (`x-den-successor`), and den-edge's `410` names back: the
    /// lowercase hex SHA-256 of the new library's id. This device knows that id and can match it; nobody else who
    /// reads the `410` learns it.
    public static func successorTag(_ id: String) -> String {
        LibraryWire.hex(Data(SHA256.hash(data: Data(id.utf8))))
    }

    /// The `{id}` in `/lib/{id}/…`: not secret, and what a `410 library_moved` names as a successor.
    public nonisolated var libraryID: String { keys.id }

    /// Ready to take a move once the current-format library has been read to its head.
    public func readyToReceive() async -> Bool {
        _ = await pull()
        return !moved && !updateRequestBlocked
            && wireMinimum >= LibraryDocument.format && switchFailure == nil
    }

    /// Delete this library on den-edge: a library a key reset started and didn't finish. One already gone is fine.
    public func forget() async {
        guard !updateRequestBlocked else { return }
        do {
            let generation = try await client.changes(since: 0, limit: 1, generation: self.generation ?? "0").generation
            try await client.delete(generation: generation ?? self.generation ?? "0")
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            DenLog.shared.error(.library, "library log requires a newer wire; unfinished reset remains queued")
        } catch {
            DenLog.shared.error(.library, "a library started for a key reset that didn't finish is still on den-edge: \(DenLog.errorClass(error))")
        }
    }

    /// Where this library stands on den-edge, or nil when den-edge can't say.
    public func standing() async -> LibraryStanding? {
        guard !updateRequestBlocked else { return nil }
        do {
            let page = try await client.changes(since: 0, limit: 1, generation: generation ?? "0")
            return page.missing ? nil : .live(head: page.head, generation: page.generation)
        } catch LibraryLogClient.LogError.libraryMoved(let successor) {
            return .moved(successor: successor)
        } catch LibraryLogClient.LogError.upgradeRequired(let minimum) {
            await rememberUpdateRequired(minimum)
            return nil
        } catch {
            return nil
        }
    }
}
