import Foundation

/// The rows under a title — the franchise, Other Versions, More Like This, You Might Also Like, More from <studio>,
/// then its people — and what each may show, for both Apple apps. Each app fetches and lays the rows out its own
/// way; which people get a row, what More Like This leaves out and what You Might Also Like skips are decided here.
public enum TitleRelatedRows {
    /// Titles one page of You Might Also Like adds: a screenful and a bit, the size Den Web's related rows page in.
    public static let pageSize = 20

    /// One person's filmography row, before it is fetched.
    public struct PersonRow: Sendable, Equatable {
        public let personID: TMDBID
        public let rowID: String
        public let heading: ShelfHeading
        public var title: String { heading.fallback }
    }

    /// The most filmography rows one title shows.
    public static let maxPersonRows = 5
    /// The most "Starring" rows, within `maxPersonRows`.
    public static let maxActorRows = 3

    /// The filmography rows a title gets, in display order: its director, creator and writer (one row each), then
    /// its top-billed leads. Each person gets one row, under their first role in that order, so an auteur who wrote
    /// and directed is "More from", not also "Written by", and a creator already credited as director does not cost
    /// the writer their row. Stops at `maxPersonRows`, so the leads are what a fully credited title gives up. Den Web
    /// builds the same rows (`personRows` in relatedRows.ts).
    public static func personRows(credits: Credits, creators: [CrewMember]) -> [PersonRow] {
        var rows: [PersonRow] = []
        var seen = Set<TMDBID>()
        func add(_ id: TMDBID, _ kind: String, _ relation: String, _ name: String) {
            guard rows.count < maxPersonRows, seen.insert(id).inserted else { return }
            rows.append(PersonRow(personID: id, rowID: "\(kind)-\(id.rawValue)", heading: .person(relation, name: name)))
        }
        if let director = credits.director, !director.name.isEmpty {
            add(director.id, "director", "more_from", director.name)
        }
        if let creator = creators.first(where: { !seen.contains($0.id) }) {
            add(creator.id, "creator", "created_by", creator.name)
        }
        if let writer = credits.writers.first(where: { !seen.contains($0.id) }) {
            add(writer.id, "writer", "written_by", writer.name)
        }
        let leads = credits.topCast().filter { !$0.name.isEmpty && !seen.contains($0.id) }
            .uniqued(by: \.id).prefix(maxActorRows)
        for actor in leads { add(actor.id, "actor", "starring", actor.name) }
        return rows
    }

    /// What no row under a title shows: every title this profile disliked, and the ones it watched while the Hide
    /// Watched setting (`den.hideWatched`) is on. With it off, a watched title is a fair answer to "what resembles
    /// this". "Watched" is the library status the rest of discovery hides by (`LibraryModel.isWatched`). Den Web's
    /// title page follows the same rule.
    public static func excluded(records: [LibraryRecord], hideWatched: Bool) -> Set<MediaIdentifier> {
        Set(records.filter { record in
            record.isActive && (record.reaction.value == .dislike || hideWatched && record.status.value == .watched)
        }.map(\.id))
    }

    /// The cards one row under a title may show (`excluded`).
    public static func visible(_ items: [MediaItem], excluded: Set<MediaIdentifier>) -> [MediaItem] {
        excluded.isEmpty ? items : items.filter { !excluded.contains($0.identifier) }
    }

    /// One page of More Like This as it may be shown: without the title itself, the franchise's members (they have
    /// their own row above) and what `excluded` leaves out.
    public static func moreLikeThis(_ items: [MediaItem], title: MediaIdentifier, franchise: Set<MediaIdentifier>,
                                    excluded: Set<MediaIdentifier>) -> [MediaItem] {
        items.filter {
            $0.identifier != title && !franchise.contains($0.identifier) && !excluded.contains($0.identifier)
        }
    }

    /// What You Might Also Like skips: the title and every card the rows above it offered — the franchise, Other
    /// Versions and every page of More Like This shown so far, its appended pages included.
    public static func fanPicksBlocked(title: MediaIdentifier, franchise: Set<MediaIdentifier>, versions: [MediaItem],
                                       moreLikeThisShown: Set<MediaIdentifier>) -> Set<MediaIdentifier> {
        var blocked: Set<MediaIdentifier> = [title]
        blocked.formUnion(franchise)
        blocked.formUnion(versions.map(\.identifier))
        blocked.formUnion(moreLikeThisShown)
        return blocked
    }
}
