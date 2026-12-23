import DenKit
import DenLibraryClient

/// How much of the Watched grid is revealed. A type-filter change resets it.
struct WatchlistPaging {
    private(set) var visibleCount = WatchlistLayout.pageSize

    /// Nothing is written once everything is revealed: the grid asks again whenever its tail is in view, and a
    /// write per ask would re-render the screen (from inside a layout pass) for no change.
    mutating func revealNext(total: Int) {
        guard visibleCount < total else { return }
        visibleCount = min(total, visibleCount + WatchlistLayout.pageSize)
    }

    mutating func reset() {
        visibleCount = WatchlistLayout.pageSize
    }
}

extension WatchlistLayout {
    enum MenuSource: Equatable {
        case saved(MediaType)
        case watched
    }

    /// A saved row has no month boundary: restore to the following card, or the previous one when the focused
    /// card was last. nil means that row has no surviving focus target.
    static func savedFocusAfterRemoving(_ id: MediaIdentifier,
                                        from records: [LibraryRecord]) -> MediaIdentifier? {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return nil }
        if index + 1 < records.count { return records[index + 1].id }
        return index > 0 ? records[index - 1].id : nil
    }

    /// Saved rows resolve their menus from the live library dictionary. Watched uses its projected record so an
    /// episode-derived series that has no title row still keeps its history actions.
    static func menuRecord(_ id: MediaIdentifier, source: MenuSource, libraryRecord: LibraryRecord?,
                           watchedRecords: [LibraryRecord]) -> LibraryRecord? {
        switch source {
        case .saved(let type):
            guard let libraryRecord, libraryRecord.id == id, id.mediaType == type,
                  libraryRecord.status.value == .watchlist else { return nil }
            return libraryRecord
        case .watched:
            return watchedRecords.first { $0.id == id }
        }
    }

    static func savedFocusTarget(afterRemoving id: MediaIdentifier, source: MenuSource,
                                 records: [LibraryRecord]) -> MediaIdentifier? {
        guard case .saved(let type) = source else { return nil }
        if let sameRow = savedFocusAfterRemoving(id, from: records.filter { $0.id.mediaType == type }) {
            return sameRow
        }
        return records.first { $0.id != id }?.id
    }
}

struct WatchlistSavedFocusRestoration {
    private(set) var requests: [MediaType: Int] = [:]
    private(set) var targets: [MediaType: MediaIdentifier] = [:]

    mutating func restore(source: WatchlistLayout.MenuSource, target: MediaIdentifier?) {
        guard case .saved = source, let target else { return }
        targets[target.mediaType] = target
        requests[target.mediaType, default: 0] &+= 1
    }
}
