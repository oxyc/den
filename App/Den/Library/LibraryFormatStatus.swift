import DenKit

/// What the TV shows about the library's format (den-spec wire/library-v4.md §10, §13): Settings › About's value,
/// and the one standing notice when this TV can't use the library as it is.
struct LibraryFormatStatus: Equatable {
    var format: LibraryFormat?
    /// A key reset or join on this TV ended without den-edge saying whose it was: its new key is kept, not adopted
    /// (`LibraryLogSync.heldMove`).
    var resetUnknown = false
    /// A valid directory activates the profile topology. An invalid authenticated replacement is also treated as
    /// profile-aware: falling back to a destructive legacy reset must never be the recovery path for corrupt state.
    var profileTopologyPresent = false

    /// The wire version, or nil before the library is opened.
    var aboutValue: String? { format.map { "v\($0.version)" } }

    /// A newer wire can change which library contains a person's activity. Once den-edge fences this build out,
    /// no library-backed surface may remain reachable behind the update notice.
    var blocksContent: Bool { format?.updateRequired == true }

    /// The standing notice, or nil when the library is usable.
    var notice: String? {
        if resetUnknown { return Self.resetUnknownNotice }
        guard let format else { return nil }
        if format.moved { return Self.movedNotice }
        if format.startRefused { return Self.startRefusedNotice }
        if format.updateRequired { return "Library update required" }
        if format.profileSetupInProgress { return "Profile setup is in progress" }
        guard let failure = format.switchFailure else {
            if format.deliveryPaused { return "Delivery paused: library rows can’t be read" }
            return nil
        }
        return failure
    }

    /// This TV's key reset ended without den-edge saying it was this TV's: the new key is kept, and nothing lost.
    static let resetUnknownNotice = "Reset outcome unknown — the new library key is kept on this TV"

    /// A key reset on another device cut this TV off (den-edge's `410 library_moved`).
    static let movedNotice = "Library moved to a new key — pair this TV again in Settings › Linked devices"

    /// den-edge holds no log for this TV's library and won't start one (`403 new_libraries_closed`).
    static let startRefusedNotice = "This TV’s library isn’t on Den — join your household’s in Settings › Linked devices"

    /// Why this TV can't join another library, or nil when it can. A move carries every document by den-spec
    /// library-v4 §12, which needs the library on v4 and nothing in it that only a newer build can read. A TV the
    /// library moved away from has nothing to carry, and joins.
    var joinBlocked: String? {
        guard let format, !format.moved else { return nil }
        if format.profileSetupInProgress {
            return "Profile setup is in progress. Finish or restore it before changing this library."
        }
        if format.updateRequired {
            return "Your library holds something only a newer version of Den can move. Update Den on this TV first."
        }
        guard format.version < 4 else { return nil }
        return "Your library is being updated. Joining another library and resetting the key wait until it's done."
    }

    /// Why this TV can't reset the library key, or nil when it can. A profile household never takes the legacy
    /// one-library reset (#277); its reset is the compound one, offered only behind the profiles activation gate.
    var resetBlocked: String? { resetBlocked(compoundResetAvailable: false) }

    func resetBlocked(compoundResetAvailable: Bool) -> String? {
        if profileTopologyPresent, !compoundResetAvailable {
            return "Profile libraries need to rotate together. Key reset will be available after Den finishes that update."
        }
        if format?.moved == true { return "This library moved to a new key on another device. Join it with a code above." }
        return joinBlocked
    }
}
