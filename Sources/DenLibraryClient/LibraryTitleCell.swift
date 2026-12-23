import DenKit
import Foundation
import Observation

/// One live view's observation of a title's library record. The view retains this cell for stable identity while it
/// is mounted and retires it when it leaves the view graph; `LibraryModel` therefore never owns browsing history.
@MainActor
@Observable
final class LibraryTitleCell {
    let identifier: MediaIdentifier
    private(set) var record: LibraryRecord?
    @ObservationIgnored let token = UUID()
    @ObservationIgnored private weak var library: LibraryModel?

    init(identifier: MediaIdentifier, record: LibraryRecord?, library: LibraryModel) {
        self.identifier = identifier
        self.record = record
        self.library = library
    }

    /// Whether this is still the live cell for the exact model/title pair a reused SwiftUI view now represents.
    func matches(_ identifier: MediaIdentifier, in library: LibraryModel) -> Bool {
        self.identifier == identifier && self.library === library
    }

    /// End this view's observation immediately. Idempotent so overlapping SwiftUI disappearance/replacement
    /// callbacks cannot retire a later cell or leave a historical id in the model's publication loop.
    func retire() {
        guard let library else { return }
        self.library = nil
        library.retireTitleCell(self)
    }

    func publish(_ record: LibraryRecord?) {
        guard library != nil, self.record != record else { return }
        self.record = record
    }
}

/// Stable view state that lazily owns one exact-title cell. Constructing SwiftUI view values does not register
/// anything: the cell is acquired only when a mounted body reads `record`, and retired explicitly on disappearance.
/// Reused view identity also rebinds atomically when its title or profile library changes.
@MainActor
@Observable
public final class LibraryTitleObserver {
    @ObservationIgnored private var cell: LibraryTitleCell?

    public init() {}

    public func record(for identifier: MediaIdentifier, in library: LibraryModel) -> LibraryRecord? {
        if cell?.matches(identifier, in: library) != true {
            cell?.retire()
            cell = library.observeTitle(identifier)
        }
        return cell?.record
    }

    public func retire() {
        cell?.retire()
        cell = nil
    }

    var cellIdentity: ObjectIdentifier? { cell.map(ObjectIdentifier.init) }
}
