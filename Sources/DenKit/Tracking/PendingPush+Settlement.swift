import Foundation

extension PendingPush {
    /// Collapse superseding writes on the same title axis; episodes remain independent coordinates.
    var axisKey: String {
        let axis: String
        switch kind {
        case .watched, .unwatched: axis = "w"
        case .list: axis = "l"
        case .rating: axis = "r"
        }
        return "\(axis)|\(id.mediaType.rawValue)|\(id.id.rawValue)|\(season ?? -1)|\(episode ?? -1)"
    }

    var orderingStamp: WireStamp {
        stamp ?? WireStamp(t: Int64(at.timeIntervalSince1970 * 1000), c: 0, d: "")
    }

    static func receipt(eventID: String) -> PendingPush {
        var push = PendingPush(kind: .watched, id: MediaIdentifier(0, .movie),
                               at: .distantPast, enqueuedAt: .distantPast)
        push.eventID = eventID
        push.completed = true
        return push
    }

    static func receipt(from source: PendingPush) -> PendingPush {
        var push = receipt(eventID: source.eventID ?? "")
        push.acknowledgedAccounts = source.acknowledgedAccounts
        push.acknowledgedRemoteRatings = source.acknowledgedRemoteRatings
        push.orphanRetiredAccounts = source.orphanRetiredAccounts
        push.discardedAccounts = source.discardedAccounts
        push.discardedProviders = source.discardedProviders
        return push
    }
}
