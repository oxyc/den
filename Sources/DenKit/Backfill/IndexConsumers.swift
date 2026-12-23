import Foundation

/// DT-E — the three thin consumers of the feature store (categories + related; suggestions deferred to
/// AUD-10/AUD-11).

/// A de-duplicating union of two title lists, the first leading, excluding the title itself + already-seen.
///
/// The detail page's "More Like This" no longer uses it: that row is the index's neighbours with TMDB's
/// recommendations only padding its end (`DetailModel.nextMoreLikeThis`), never interleaved. Kept, with its tests,
/// as the general-purpose helper it is.
public enum RelatedRows {
    public static func union(tmdb: [MediaItem], ann: [MediaItem],
                             excludingSeen seen: Set<MediaIdentifier> = [],
                             selfID: MediaIdentifier) -> [MediaItem] {
        var taken = seen
        taken.insert(selfID)
        var out: [MediaItem] = []
        for item in tmdb + ann where taken.insert(item.identifier).inserted { out.append(item) }
        return out
    }
}

/// DT-E AC7 — a title's primary genre: the corpus's authoritative label when it is known, else the DT-A IDF
/// heuristic over the TMDB genre ids (so a Crime+Drama title still leans Crime before it's labelled).
///
/// Two places the label can come from, in order. An atlas `/index/row` card carries its own
/// `primaryGenre` — no lookup at all. Anything else (a TMDB discover row, a search result) is looked up in
/// `labels`, a snapshot of what `AtlasIndex` has already fetched; a title not in it falls through to the
/// heuristic, exactly as a title outside the on-device index used to.
public enum IndexPrimaryGenre {
    /// What the corpus calls this title, or nil if nothing has said.
    public static func labelled(_ identifier: MediaIdentifier, carried: String?,
                                labels: [MediaIdentifier: IndexRecord]) -> String? {
        carried ?? labels[identifier]?.primaryGenre
    }

    /// Resolved TMDB genre id: the corpus's primary label when it maps to this media type, else the rarity
    /// fallback.
    public static func resolveID(_ identifier: MediaIdentifier, carried: String?, genreIDs: [Int],
                                 labels: [MediaIdentifier: IndexRecord]) -> Int? {
        if let label = labelled(identifier, carried: carried, labels: labels),
           let indexed = GenreCatalog.id(named: label, identifier.mediaType) {
            return indexed
        }
        return LibraryInsights.primaryGenre(genreIDs)
    }

    /// Resolved primary genre **name** (nil only if neither the corpus nor the IDF heuristic can name one).
    public static func resolve(_ identifier: MediaIdentifier, carried: String?, genreIDs: [Int],
                               labels: [MediaIdentifier: IndexRecord]) -> String? {
        if let label = labelled(identifier, carried: carried, labels: labels) { return label }
        return LibraryInsights.primaryGenre(genreIDs).flatMap { GenreCatalog.name($0, identifier.mediaType) }
    }

    /// Whether a title belongs on a genre shelf, rather than merely carrying that genre secondarily in TMDB.
    public static func matches(_ item: MediaItem, genreID: Int,
                               labels: [MediaIdentifier: IndexRecord]) -> Bool {
        resolveID(item.identifier, carried: item.primaryGenre, genreIDs: item.genreIDs, labels: labels)
            == genreID
    }
}
