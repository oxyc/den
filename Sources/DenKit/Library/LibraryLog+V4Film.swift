import Foundation

/// A film's watch state on a v4 library (den-spec wire/library-v4.md §8). Finishing or marking a film adds its
/// viewing's play to `watch`, and an un-watch writes `watch.cleared`; SIMKL delivery reads both, so they go through
/// den-core's `apply_write`, which keeps `status` and `resume` in step with `watch`. The TV's other title fields —
/// reaction, deletion, dismissal, dates — are its own and are laid over the document first (`LibraryDocument.title`).
extension LibraryLog {
    /// The §8 writes that carry the TV's newer `status` and `resume` into the film's document, in order, to apply on the
    /// held documents (`applyStaged`). `filmWrites` sees only that the TV's stamp on a field is newer than the
    /// document's; den-core may still write nothing — a mark on a film already watched, or an edit older than another
    /// of the film's stamps. The record keeps its newer stamp, so the same write would be asked again on every push:
    /// like an episode's, a write den-core wrote nothing for is remembered and not asked again.
    /// `held` is the document as last read, as a title row (`LibraryDocument.titleRow`).
    func filmWrites(_ row: TitleRow, held: TitleRow?) throws -> [StagedWrite] {
        try statusWrites(row, held: held).compactMap { write in
            let key = "title:\(row.title.type.rawValue):\(row.title.id):\(write["kind"]?.string ?? "")"
            let at = Int64(write["at"]?.array?.first?.number ?? 0)
            guard at > decidedEdits[key] ?? 0 else { return nil }
            return StagedWrite(op: try Self.op(write, target: row.title), decided: key, at: at,
                               diagnostic: Self.filmWriteDiagnostic(write["kind"]?.string))
        }
    }

    private static let removalSuffix = ":watchlist_remove"

    /// The document a staged write's `decided` key names, when that write is a `watchlist_remove`.
    static func removalDocument(_ decided: String) -> String? {
        decided.hasSuffix(removalSuffix) ? String(decided.dropLast(removalSuffix.count)) : nil
    }

    private func statusWrites(_ row: TitleRow, held: TitleRow?) throws -> [[String: JSONValue]] {
        let statusNewer = row.status.at > (held?.status.at ?? .zero)
        let resumeNewer = row.resume.at > (held?.resume.at ?? .zero)
        let wasWatched = held?.status.value == .watched
        var writes: [[String: JSONValue]] = []
        var stamp = row.status.at
        // An un-watch resets the position with the status (`LibraryStateMachine.unwatch`), as Den Web's does. A watched
        // film only put back on the watchlist keeps its play: that is a plain status, below.
        if statusNewer, wasWatched, row.status.value != .watched, resumeNewer, row.resume.value == 0 {
            writes.append(["kind": .string("unwatch"), "at": try SyncCore.value(row.status.at)])
            // A later status at the same instant (an un-watch into the watchlist) must outrank the un-watch's `none`.
            stamp.c += 1
        } else if resumeNewer, row.resume.value > 0 {
            var write: [String: JSONValue] = ["kind": .string("progress"), "value": .number(row.resume.value),
                                              "at": try SyncCore.value(row.resume.at)]
            if let seconds = row.resume.seconds { write["seconds"] = .number(seconds) }
            // Without it every reader infers movement from successive positions, and a pause reads as playing.
            if let playing = row.resume.playing { write["playing"] = .bool(playing) }
            writes.append(write)
        } else if statusNewer, row.status.value == .watched {
            var write: [String: JSONValue] = ["kind": .string("mark_watched"), "at": try SyncCore.value(row.status.at)]
            if let watchedAt = row.watchedAt { write["watched_at"] = .number(Double(watchedAt)) }
            writes.append(write)
        }
        // Off the watchlist (`LibraryStateMachine.remove`): den-core decides the status, `watched` while the film still
        // shows a play.
        if statusNewer, held?.status.value == .watchlist, row.status.value == .none {
            writes.append(["kind": .string("watchlist_remove"), "at": try SyncCore.value(row.status.at)])
            return writes
        }
        // Every other status (the watchlist, a status cleared without a viewing) is a plain title field.
        let derived: Set<WatchStatus> = [.watched, .inProgress]
        if statusNewer, !derived.contains(row.status.value), !(wasWatched && row.status.value == .none) {
            writes.append(["kind": .string("title"), "at": try SyncCore.value(stamp),
                           "fields": .object(["status": .string(row.status.value.rawValue)])])
        }
        return writes
    }
}
