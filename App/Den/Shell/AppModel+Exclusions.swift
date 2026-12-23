import DenKit
import Foundation

extension AppModel {
    /// What no row under a title shows (`TitleRelatedRows.excluded`): what the active personalizing profile disliked,
    /// and what it watched while Hide Watched is on. Visitor's local activity deliberately produces no signal.
    func excludedFromRecommendations() -> Set<MediaIdentifier> {
        TitleRelatedRows.excluded(records: discoveryRecords, hideWatched: preferences.hideWatched)
    }
}
