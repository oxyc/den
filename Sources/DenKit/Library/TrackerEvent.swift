import Foundation

/// An immutable user action. Transported in its own encrypted settings row, never inside a title's
/// bounded state row. The after snapshot also repairs a projection write interrupted by a crash.
public struct TrackerEvent: Codable, Sendable, Equatable {
    public struct Change: Codable, Sendable, Equatable {
        public let before: JSONValue
        public let after: JSONValue
    }
    public let schema: Int
    public let id: String
    public let at: WireStamp
    public let changes: [String: Change]
    public let before: WireRow
    public let after: WireRow

    public var key: String { "tracker-event:" + id }

    public func row() throws -> WireRow {
        let payload = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        return .settings(SettingsRow(schema: 2, name: key,
                                     values: ["event": WireStamped(.string(payload), at: at)]))
    }

    public static func from(_ row: WireRow) -> TrackerEvent? {
        guard case .settings(let settings) = row, settings.name.hasPrefix("tracker-event:"),
              case .string(let payload) = settings.values["event"]?.value,
              let event = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)),
              event.schema == 1, event.key == settings.name, event.at == settings.values["event"]?.at,
              event.before.name == event.after.name, event.after.settings == nil else { return nil }
        return event
    }

    /// Same contract as den-edge/web trackerEvents.ts. Call only for local actions; imports retain events
    /// they already carry but never manufacture new user intent.
    public static func capture(before: WireRow, after: WireRow, at: WireStamp,
                               id: String = UUID().uuidString.lowercased()) throws -> TrackerEvent? {
        guard before.name == after.name, after.settings == nil else { return nil }
        return try SyncCore.call(["op": .string("capture"), "before": SyncCore.value(before),
                                  "after": SyncCore.value(after), "at": SyncCore.value(at), "id": .string(id)])
    }

    public func json() throws -> JSONValue {
        try JSONValue.parse(JSONEncoder().encode(self))
    }

    /// Only an explicit action whose field still wins the merged state may be delivered. A later undo,
    /// import or edit invalidates old backlog without discarding the historical event.
    public func pushes(current: WireRow, now: Date = Date()) throws -> [PendingPush] {
        try commands(current: current).map { $0.pending(now: now) }
    }

    /// The policy's verdict on its own, before it is stamped into pending pushes.
    ///
    /// Split out because this half is what crosses the Rust boundary and the half worth remembering: it is a
    /// pure function of the event and the row (den-core's `commands(event, current)` takes nothing else, and
    /// that crate has no clock at all), so while the row holds still the answer cannot move. The stamping
    /// stays outside, so a remembered verdict is still stamped with the time it is used.
    func commands(current: WireRow) throws -> [SyncCore.Command] {
        try SyncCore.call([
            "op": .string("commands"), "event": SyncCore.value(self), "current": SyncCore.value(current),
        ])
    }
}
