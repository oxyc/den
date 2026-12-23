import DenKit
import Foundation

/// What `LibraryModel` publishes from one read of its store: the records by id and the three collections. Built
/// off the main actor (`build`), so the model's only work on it is assigning the result.
struct LibraryCollections: Sendable {
    var byID: [MediaIdentifier: LibraryRecord] = [:]
    var watchlist: [LibraryRecord] = []
    var continueWatching: [LibraryRecord] = []
    var watched: [LibraryRecord] = []
    /// Raw searchable display projection in store order. Keeping this beside the other off-main projections lets
    /// player progress/reaction writes avoid restarting Search when no card field or membership changed.
    var searchableItems: [MediaItem] = []
    /// The records `LibraryModel.hydrateMissingDisplay` would fetch a title for, in the store's order.
    var needingDisplay: [LibraryRecord] = []

    /// A build, with what differs from the collections it was compared against.
    struct Built: Sendable {
        let collections: LibraryCollections
        let rawChanged: Bool
        let watchlistChanged: Bool
        let continueWatchingChanged: Bool
        let watchedChanged: Bool
        let projectionChanged: Bool
        let searchableChanged: Bool
        /// Stable for display-only hydration, but changes with the fields Atlas uses as taste evidence.
        let tasteFingerprint: Int
    }

    /// `active` (the store's `allActive()` order) as the model publishes it, compared against `previous`.
    @concurrent
    static func build(_ active: [LibraryRecord], allowed: Set<MediaIdentifier>?,
                      previous: LibraryCollections) async -> Built {
        var next = projecting(active, allowed: allowed)
        next.byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
        next.searchableItems = active.map(\.displayItem)
        let watchlistChanged = next.watchlist != previous.watchlist
        let continueWatchingChanged = next.continueWatching != previous.continueWatching
        let watchedChanged = next.watched != previous.watched
        return Built(collections: next, rawChanged: next.byID != previous.byID,
                     watchlistChanged: watchlistChanged,
                     continueWatchingChanged: continueWatchingChanged,
                     watchedChanged: watchedChanged,
                     projectionChanged: watchlistChanged || continueWatchingChanged || watchedChanged,
                     searchableChanged: next.searchableItems != previous.searchableItems,
                     tasteFingerprint: tasteFingerprint(active))
    }

    /// Atlas's recommendation task needs a taste key, not a display-metadata revision. Computing this in a
    /// SwiftUI body sorted and hashed the complete library on the main actor on every unrelated repaint.
    /// Build it once beside the other off-main library projections instead.
    private static func tasteFingerprint(_ records: [LibraryRecord]) -> Int {
        var taste = Hasher()
        for record in records.sorted(by: {
            if $0.id.mediaType != $1.id.mediaType {
                return $0.id.mediaType.rawValue < $1.id.mediaType.rawValue
            }
            return $0.id.id.rawValue < $1.id.id.rawValue
        }) {
            taste.combine(record.id)
            taste.combine(record.status.value.rawValue)
            taste.combine(record.status.at)
            taste.combine(record.reaction.value?.rawValue ?? "none")
            taste.combine(record.reaction.at)
            taste.combine(record.watchedAt?.timeIntervalSinceReferenceDate ?? 0)
        }
        return taste.finalize()
    }

    /// The three collections and the records needing display, from `raw` in the store's order, the watchlist latest
    /// listed first (`LibraryRecord.listedAt`); `byID` is left empty.
    /// Restricted profiles (`allowed` non-nil) see an unapproved title's rich fields redacted.
    static func projecting(_ raw: [LibraryRecord], allowed: Set<MediaIdentifier>?) -> LibraryCollections {
        let positions = Dictionary(uniqueKeysWithValues: raw.enumerated().map { ($0.element.id, $0.offset) })
        let active = raw.map { redacting($0, allowed: allowed) }
        // Watchlist + watched require a poster: a tracker/companion pull can materialize a record from a
        // bare tmdb id (P4 / COMP-07) with no title/poster, and a nameless placeholder card is worse than a
        // brief absence — `hydrateMissingDisplay` resolves them so they reappear complete. Continue Watching
        // is left unfiltered (a just-played title is seeded via `seedDisplay`; hydration still fills any gap).
        // The watched order's dates are worked out once per record rather than twice per comparison.
        let watched = active.filter { $0.status.value == .watched && $0.posterPath != nil }
            .map { (date: LibraryCollectionPresentation.effectiveWatchDate(of: $0) ?? .distantPast, record: $0) }
            .sorted {
                $0.date != $1.date
                    ? $0.date > $1.date
                    : orderedByStore($0.record, before: $1.record, positions: positions)
            }
            .map(\.record)
        return LibraryCollections(
            watchlist: active.filter { $0.status.value == .watchlist && $0.posterPath != nil }
                .sorted { watchlistOrder($0, $1, positions: positions) },
            continueWatching: active.filter { $0.status.value == .inProgress }
                .sorted { continueOrder($0, $1, positions: positions) },
            watched: watched,
            needingDisplay: raw.filter { $0.needsDisplayRefresh || allowed?.contains($0.id) == false })
    }

    /// Reproject exact approval-membership changes without re-redacting and repartitioning every active record.
    /// Array removal still shifts storage, but policy work and ordering comparisons are limited to the changed rows.
    /// Returns the number of active rows inspected so performance tests can distinguish this path from a full build.
    mutating func reproject(
        _ identifiers: Set<MediaIdentifier>, rawByID: [MediaIdentifier: LibraryRecord],
        positions: [MediaIdentifier: Int], allowed: Set<MediaIdentifier>?
    ) -> Int {
        var inspected = 0
        for identifier in identifiers {
            guard let raw = rawByID[identifier], positions[identifier] != nil else { continue }
            inspected += 1
            watchlist.removeAll { $0.id == identifier }
            continueWatching.removeAll { $0.id == identifier }
            watched.removeAll { $0.id == identifier }
            needingDisplay.removeAll { $0.id == identifier }

            let record = Self.redacting(raw, allowed: allowed)
            switch record.status.value {
            case .watchlist where record.posterPath != nil:
                watchlist.insert(record, at: watchlist.firstIndex {
                    Self.watchlistOrder(record, $0, positions: positions)
                } ?? watchlist.endIndex)
            case .inProgress:
                continueWatching.insert(record, at: continueWatching.firstIndex {
                    Self.continueOrder(record, $0, positions: positions)
                } ?? continueWatching.endIndex)
            case .watched where record.posterPath != nil:
                watched.insert(record, at: watched.firstIndex {
                    Self.watchedOrder(record, $0, positions: positions)
                } ?? watched.endIndex)
            default:
                break
            }
            if raw.needsDisplayRefresh || allowed?.contains(identifier) == false {
                let position = positions[identifier] ?? .max
                needingDisplay.insert(raw, at: needingDisplay.firstIndex {
                    (positions[$0.id] ?? .max) > position
                } ?? needingDisplay.endIndex)
            }
        }
        return inspected
    }

    private static func watchlistOrder(
        _ lhs: LibraryRecord, _ rhs: LibraryRecord, positions: [MediaIdentifier: Int]
    ) -> Bool {
        lhs.listedAt != rhs.listedAt
            ? lhs.listedAt > rhs.listedAt
            : orderedByStore(lhs, before: rhs, positions: positions)
    }

    private static func continueOrder(
        _ lhs: LibraryRecord, _ rhs: LibraryRecord, positions: [MediaIdentifier: Int]
    ) -> Bool {
        lhs.progress.at != rhs.progress.at
            ? lhs.progress.at > rhs.progress.at
            : orderedByStore(lhs, before: rhs, positions: positions)
    }

    private static func watchedOrder(
        _ lhs: LibraryRecord, _ rhs: LibraryRecord, positions: [MediaIdentifier: Int]
    ) -> Bool {
        let lhsDate = LibraryCollectionPresentation.effectiveWatchDate(of: lhs) ?? .distantPast
        let rhsDate = LibraryCollectionPresentation.effectiveWatchDate(of: rhs) ?? .distantPast
        return lhsDate != rhsDate
            ? lhsDate > rhsDate
            : orderedByStore(lhs, before: rhs, positions: positions)
    }

    private static func orderedByStore(
        _ lhs: LibraryRecord, before rhs: LibraryRecord, positions: [MediaIdentifier: Int]
    ) -> Bool {
        (positions[lhs.id] ?? .max) < (positions[rhs.id] ?? .max)
    }

    private static func redacting(_ record: LibraryRecord, allowed: Set<MediaIdentifier>?) -> LibraryRecord {
        guard let allowed, !allowed.contains(record.id) else { return record }
        var redacted = record
        redacted.title = "\(record.id.mediaType == .tv ? "TV" : "Movie") #\(record.id.id.rawValue)"
        redacted.posterPath = nil
        redacted.year = nil
        redacted.genreIDs = []
        redacted.voteAverage = nil
        return redacted
    }
}
