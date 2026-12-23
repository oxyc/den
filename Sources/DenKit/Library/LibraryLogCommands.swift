import Foundation

extension LibraryLog {
    /// The commands an event implies against `row`, from memory while that row has not moved.
    ///
    /// Reconciliation asks the shared policy once per journalled event, and it reconciles on every sync. With
    /// 622 events on one device that was 1,244 crossings of the Rust boundary a minute while nothing happened
    /// — a JSON encode, an FFI hop and a decode each — and the outbox discards roughly nineteen answers in
    /// twenty on arrival, because an event id it already holds returns immediately.
    ///
    /// The verdict is a pure function of the event and the row: den-core's `commands(event, current)` takes
    /// nothing else, and that crate has no clock anywhere in it. So an unchanged row cannot produce a changed
    /// answer, and the row is compared by value rather than trusted to be stable — a later undo, import or
    /// edit is exactly what must invalidate old backlog.
    ///
    /// Stamping stays outside this, so a remembered verdict is still stamped with the time it is used rather
    /// than the time it was computed.
    func commands(for event: TrackerEvent, row: WireRow) throws -> [SyncCore.Command] {
        if let remembered = commandVerdicts[event.id], remembered.row == row { return remembered.commands }
        let commands = try event.commands(current: row)
        commandVerdicts[event.id] = (row, commands)
        return commands
    }
}
