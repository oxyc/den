import DenKit
import Foundation

/// What a screen needs from the corpus, in one value.
///
/// The three are read together and change together — a screen composes its rows from the `taxonomy`, loads
/// them through `atlas`, and resolves a poster's genre from `labels` — so they travel as one rather than as
/// three injected closures per screen. It is what a screen used to get by being handed the on-device index.
///
/// All three are empty/nil when no dataset addon answers index queries. That is the honest state: no label
/// rows, and every primary genre falls to the IDF heuristic over TMDB's genre ids.
struct IndexAccess {
    /// The corpus over HTTP — rows, labels. nil ⇒ a label row loads nothing.
    var atlas: AtlasIndex?
    /// The vocabularies the browse catalogue composes rows from, fetched once at launch.
    var taxonomy: (subgenres: [String], moods: [String]) = ([], [])
    /// What has been asked about so far, for the readers that run during layout and cannot await.
    var labels: [MediaIdentifier: IndexRecord] = [:]

    /// Nothing known — no addon, or a test that does not care.
    static let none = IndexAccess(atlas: nil)
}

extension AppModel {
    /// This app model's corpus access, as a screen takes it.
    var indexAccess: IndexAccess {
        IndexAccess(atlas: atlas, taxonomy: indexTaxonomy, labels: indexLabels)
    }
}
