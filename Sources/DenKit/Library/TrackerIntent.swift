import Foundation

/// What another device did in the record log, as the writes the watch trackers need (Den Web epic §C, "Writes").
/// A title the web puts on the watchlist or marks watched, an episode it marks Seen, a reaction it sets — each
/// reaches the trackers the way this TV's own action would.
///
/// Never a removal or a cleared rating: those destroy on the far side, and a merged or replayed row must not be
/// able to empty a tracker. A series marked watched goes as its episodes, as the TV's own marks do.
public enum TrackerIntent: Sendable, Equatable {
    case listed(MediaIdentifier, at: Date)
    case watched(MediaIdentifier, season: Int?, episode: Int?, at: Date)
    case reacted(MediaIdentifier, Reaction, at: Date)

    /// The intents in `after`, a row another device wrote, over `before`, the row as this device last saw it. Only
    /// edits stamped by another device, newer than what was seen and later than `since`, count — so catching up on
    /// an old log doesn't replay a library's history into the trackers.
    static func from(before: WireRow?, after: WireRow, localDevices: Set<String>, since: Date) -> [TrackerIntent] {
        switch after {
        case .title(let row):
            return titleIntents(row, over: before?.title, localDevices: localDevices, since: since)
        case .episode(let row):
            let old = before?.episode?.progress
            let newlyWatched = (old?.value ?? 0) < LibraryRecord.watchedThreshold || old?.viewing != row.progress.viewing
            guard row.title.type == .tv,
                  fresh(row.progress.at, over: old?.at, localDevices: localDevices, since: since),
                  row.progress.value >= LibraryRecord.watchedThreshold, newlyWatched else { return [] }
            return [.watched(MediaIdentifier(row.title.id, .tv), season: row.season, episode: row.episode,
                             at: date(row.progress.at))]
        case .document(let document):
            guard let title = document.titleRow else { return [] }
            let old = before?.document?.titleRow.map(WireRow.title)
            return from(before: old, after: .title(title), localDevices: localDevices, since: since)
        case .settings, .watch, .receipt:
            return []
        }
    }

    private static func titleIntents(_ row: TitleRow, over old: TitleRow?, localDevices: Set<String>,
                                     since: Date) -> [TrackerIntent] {
        guard row.title.type != .person, !row.deleted.value else { return [] }
        let id = MediaIdentifier(row.title.id, row.title.type)
        var intents: [TrackerIntent] = []
        if fresh(row.status.at, over: old?.status.at, localDevices: localDevices, since: since) {
            switch row.status.value {
            case .watchlist: intents.append(.listed(id, at: date(row.status.at)))
            case .watched where id.mediaType == .movie:
                intents.append(.watched(id, season: nil, episode: nil, at: date(row.status.at)))
            default: break
            }
        }
        if fresh(row.reaction.at, over: old?.reaction.at, localDevices: localDevices, since: since),
           let reaction = row.reaction.value, reaction != .seen {
            intents.append(.reacted(id, reaction, at: date(row.reaction.at)))
        }
        return intents
    }

    private static func fresh(_ stamp: WireStamp, over old: WireStamp?, localDevices: Set<String>,
                              since: Date) -> Bool {
        !localDevices.contains(stamp.d) && stamp > (old ?? .zero) && date(stamp) > since
    }

    private static func date(_ stamp: WireStamp) -> Date {
        Date(timeIntervalSince1970: Double(stamp.t) / 1000)
    }
}
