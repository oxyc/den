struct AssistantPermissionsLoadTicket: Equatable {
    fileprivate let id: UInt64
    fileprivate let authority: ObjectIdentifier
}

/// One visible assistant-permission read at a time. A replacement authority or an authoritative mutation readback
/// supersedes the old read, whose late answer can no longer publish or clear the successor's busy state.
struct AssistantPermissionsLoadLease {
    private var active: AssistantPermissionsLoadTicket?
    private var nextID: UInt64 = 0

    var isLoading: Bool { active != nil }

    mutating func begin(authority: ObjectIdentifier, supersede: Bool = false) -> AssistantPermissionsLoadTicket? {
        if !supersede, active?.authority == authority { return nil }
        nextID &+= 1
        let ticket = AssistantPermissionsLoadTicket(id: nextID, authority: authority)
        active = ticket
        return ticket
    }

    func owns(_ ticket: AssistantPermissionsLoadTicket, authority: ObjectIdentifier) -> Bool {
        active == ticket && ticket.authority == authority
    }

    mutating func finish(_ ticket: AssistantPermissionsLoadTicket) {
        if active == ticket { active = nil }
    }

    mutating func retire() { active = nil }
}
