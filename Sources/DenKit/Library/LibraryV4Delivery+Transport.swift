import Foundation

public struct LibraryTrackerConnection: Sendable, Equatable {
    public let provider: String
    public let account: String
    public let token: String
}

extension LibraryLog {
    /// Connected tracker credentials from the current library settings document.
    public func trackerConnections() -> [LibraryTrackerConnection] {
        guard wireMinimum >= LibraryDocument.format else { return [] }
        let trackers = known.values.compactMap(\.row.settings).first { $0.name == "trackers" }
        return (trackers?.values ?? [:]).compactMap { name, setting in
            guard !name.hasSuffix(".token"), let split = name.firstIndex(of: ":"),
                  case .string(let encoded)? = setting.value,
                  let data = encoded.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = object["access_token"] as? String, !token.isEmpty else { return nil }
            return LibraryTrackerConnection(provider: String(name[..<split]),
                                            account: String(name[name.index(after: split)...]), token: token)
        }
    }

    static func deliverySince(_ row: SettingsRow) -> WireStamp? {
        guard case .string(let encoded)? = row.values["since"]?.value,
              let data = encoded.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WireStamp.self, from: data)
    }

    static func remote(_ snapshot: TrackerJournalSnapshot, target: [String: JSONValue], simkl: Bool) -> JSONValue {
        let id = Int(target["id"]?.numberValue ?? 0)
        let media = MediaType(rawValue: target["media"]?.stringValue ?? "movie") ?? .movie
        let season = target["season"]?.numberValue.map(Int.init)
        let episode = target["episode_number"]?.numberValue.map(Int.init)
        let item = TrackedItem(id: MediaIdentifier(id, media), season: season, episode: episode)
        let watched = snapshot.watched.first { $0.item == item }
        let listed = snapshot.watchlist.first { $0.id == item.id }
        let rated = snapshot.ratings.first { $0.id == item.id }
        func ms(_ date: Date) -> JSONValue { .number((date.timeIntervalSince1970 * 1_000).rounded(.up)) }
        return .object([
            "authoritative": .bool(true), "account_matches": .bool(true), "simkl": .bool(simkl),
            "watched": watched.map { .object(["at": ms($0.watchedAt)]) } ?? .null,
            "listed": listed.map { .object(["at": ms($0.addedAt)]) } ?? .null,
            "rated": rated.map { .object(["at": ms($0.ratedAt),
                "value": $0.rating.map { .number(Double($0)) } ?? .null]) } ?? .null,
            "any_title_watch": .bool(snapshot.watched.contains { $0.item.id == item.id }),
            "unknown_or_newer_title_watch": .bool(false),
            "episodes_complete": .bool(snapshot.episodesComplete), "plays": .array([]),
            "unwatch_then_remark": .bool(false),
        ])
    }

    static func send(_ command: JSONValue, target: [String: JSONValue],
                     through tracker: any WatchTracker) async -> Bool {
        guard case .object(let fields) = command, case .string(let kind)? = fields["kind"] else { return false }
        let id = Int(target["id"]?.numberValue ?? 0)
        let media = MediaType(rawValue: target["media"]?.stringValue ?? "movie") ?? .movie
        let season = target["season"]?.numberValue.map(Int.init)
        let episode = target["episode_number"]?.numberValue.map(Int.init)
        let item = TrackedItem(id: MediaIdentifier(id, media), season: season, episode: episode)
        switch kind {
        case "watched":
            let watchedAt = fields["watched_at"]?.numberValue.map { Date(timeIntervalSince1970: $0 / 1_000) } ?? Date()
            return await tracker.pushWatched([WatchedMark(item: item, watchedAt: watchedAt)])
        case "unwatched": return await tracker.pushUnwatched([item])
        case "list": return await tracker.pushList([ListChange(id: item.id, added: fields["added"]?.boolValue ?? false)])
        case "rating":
            return await tracker.pushRatings([RatingChange(id: item.id,
                rating: fields["rating"]?.numberValue.map(Int.init), ratedAt: Date())])
        default: return false
        }
    }
}

private extension JSONValue {
    var stringValue: String? { if case .string(let value) = self { value } else { nil } }
    var numberValue: Double? { if case .number(let value) = self { value } else { nil } }
    var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
}

extension JSONValue {
    var array: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
}

extension ConfigValue {
    var stringArrayValue: [String]? { if case .stringArray(let value) = self { value } else { nil } }
}
