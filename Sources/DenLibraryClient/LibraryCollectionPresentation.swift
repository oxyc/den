import DenKit
import Foundation

/// Platform-neutral presentation rules for a synced library collection. Apple clients can share these decisions
/// while rendering them as focus rows on TV or touch grids on iPhone and iPad.
public enum LibraryMediaFilter: String, CaseIterable, Sendable {
    case all = "All"
    case movies = "Movies"
    case series = "Series"

    public func includes(_ type: MediaType) -> Bool {
        switch self {
        case .all: true
        case .movies: type == .movie
        case .series: type == .tv
        }
    }

    public static func hasChoices(_ records: [LibraryRecord]) -> Bool {
        Set(records.map(\.id.mediaType)).count > 1
    }
}

public enum LibrarySortOrder: String, CaseIterable, Sendable {
    case recent = "Recent"
    case title = "Title"
    case year = "Year"
}

public struct LibraryWatchedGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let records: [LibraryRecord]

    public init(id: String, title: String, records: [LibraryRecord]) {
        self.id = id
        self.title = title
        self.records = records
    }
}

public enum LibraryCollectionPresentation {
    /// Who belongs in the watchlist's saved list (of one media type, or of every type): every watchlisted title.
    /// A series the viewer has started stays in it until they remove it; only the billboard on top of the Apple TV
    /// watchlist leaves started series out.
    public static func saved(_ watchlist: [LibraryRecord], type: MediaType? = nil) -> [LibraryRecord] {
        guard let type else { return watchlist }
        return watchlist.filter { $0.id.mediaType == type }
    }

    public static func records(
        _ records: [LibraryRecord],
        query: String = "",
        filter: LibraryMediaFilter = .all,
        sort: LibrarySortOrder = .recent
    ) -> [LibraryRecord] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return records
            .filter { filter.includes($0.id.mediaType) }
            .filter { needle.isEmpty || $0.title.localizedCaseInsensitiveContains(needle) }
            .sorted { lhs, rhs in
                switch sort {
                case .recent:
                    let lhsDate = recency(of: lhs)
                    let rhsDate = recency(of: rhs)
                    return lhsDate == rhsDate ? stableID(lhs) < stableID(rhs) : lhsDate > rhsDate
                case .title:
                    let order = lhs.title.localizedStandardCompare(rhs.title)
                    return order == .orderedSame ? stableID(lhs) < stableID(rhs) : order == .orderedAscending
                case .year:
                    if lhs.year != rhs.year { return (lhs.year ?? Int.min) > (rhs.year ?? Int.min) }
                    let order = lhs.title.localizedStandardCompare(rhs.title)
                    return order == .orderedSame ? stableID(lhs) < stableID(rhs) : order == .orderedAscending
                }
            }
    }

    /// Matches web and tvOS: dated watches newest first by month, undated imports in an Earlier group last.
    public static func watchedGroups(
        _ records: [LibraryRecord],
        calendar: Calendar = .current,
        locale: Locale = .current
    ) -> [LibraryWatchedGroup] {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        var order: [String] = []
        var titles: [String: String] = [:]
        var grouped: [String: [LibraryRecord]] = [:]
        let ordered = records.sorted { lhs, rhs in
            let lhsDate = effectiveWatchDate(of: lhs) ?? .distantPast
            let rhsDate = effectiveWatchDate(of: rhs) ?? .distantPast
            return lhsDate == rhsDate ? stableID(lhs) < stableID(rhs) : lhsDate > rhsDate
        }
        for record in ordered {
            let validDate = effectiveWatchDate(of: record)
            let key: String
            if let validDate {
                let parts = calendar.dateComponents([.year, .month], from: validDate)
                key = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
                if titles[key] == nil {
                    titles[key] = validDate.formatted(style.month(.wide).year())
                }
            } else {
                key = "earlier"
                if titles[key] == nil { titles[key] = "Earlier" }
            }
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(record)
        }
        return order.compactMap { key in
            grouped[key].map { LibraryWatchedGroup(id: key, title: titles[key] ?? key, records: $0) }
        }
    }

    private static func recency(of record: LibraryRecord) -> Date {
        switch record.status.value {
        case .watched: effectiveWatchDate(of: record) ?? .distantPast
        case .inProgress: record.progress.at
        case .watchlist: record.listedAt
        case .none: record.addedAt
        }
    }

    /// `watchedAt` is the first watch. A completed replay advances the watched status stamp while deliberately
    /// retaining that first-watch date, so presentation uses the later valid date as the latest watched activity.
    public static func effectiveWatchDate(of record: LibraryRecord) -> Date? {
        let first = record.watchedAt.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
        let status = record.status.value == .watched && record.status.at.timeIntervalSince1970 > 0
            ? record.status.at
            : nil
        return [first, status].compactMap { $0 }.max()
    }

    private static func stableID(_ record: LibraryRecord) -> String {
        "\(record.id.mediaType.rawValue):\(record.id.id.rawValue)"
    }
}
