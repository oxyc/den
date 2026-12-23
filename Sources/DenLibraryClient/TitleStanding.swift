import DenKit

/// What the library says of a title, as its poster's corner badge shows it on Apple TV and on iPhone/iPad alike —
/// one decision, so the two never disagree about a title. Den Web marks the same three (`standings` in
/// `web/src/lib/library.ts`).
public enum TitleStanding: Sendable, Equatable {
    case watched, watchlist, watching

    /// Seen, on the watchlist, or being watched — a series with an episode mark counts as being watched unless it
    /// is seen as a whole. nil for a title the library holds nothing of.
    public static func of(_ record: LibraryRecord?, started: Bool) -> TitleStanding? {
        switch record.flatMap({ $0.isDeleted.value ? nil : $0 })?.status.value {
        case .watched: .watched
        case .inProgress: .watching
        case .watchlist: started ? .watching : .watchlist
        case .some(.none), nil: started ? .watching : nil
        }
    }

    /// The badge's SF Symbol.
    public var symbol: String {
        switch self {
        case .watched: "checkmark"
        case .watchlist: "bookmark.fill"
        case .watching: "play.fill"
        }
    }

    /// What VoiceOver says for the badge, as the catalog's English key.
    public var label: String {
        switch self {
        case .watched: "Seen"
        case .watchlist: "On your watchlist"
        case .watching: "Watching"
        }
    }
}
