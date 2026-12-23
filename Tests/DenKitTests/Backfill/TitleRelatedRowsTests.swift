@testable import DenKit
import Foundation
import Testing

/// The rows under a title, as Apple TV and iPhone both build them.
@Suite("Title related rows")
struct TitleRelatedRowsTests {
    private static func crew(_ id: Int, _ name: String, _ job: String) -> CrewMember {
        CrewMember(id: TMDBID(id), name: name, job: job, department: "", profilePath: nil)
    }
    private static func cast(_ count: Int) -> [CastMember] {
        (0..<count).map { CastMember(id: TMDBID(500 + $0), name: "Lead \($0)", character: "", profilePath: nil, order: $0) }
    }
    private func titles(_ credits: Credits, creators: [CrewMember] = []) -> [String] {
        TitleRelatedRows.personRows(credits: credits, creators: creators).map(\.title)
    }
    private static func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "", posterPath: "/p.jpg",
                  backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }
    private static func record(_ id: Int, reaction: Reaction? = nil, watched: Bool = false) -> LibraryRecord {
        LibraryRecord(id: MediaIdentifier(id, .movie), status: watched ? .watched : .watchlist, reaction: reaction,
                      addedAt: Date(), at: Date())
    }

    @Test("a film whose writer is not its director gets both rows")
    func distinctWriterAndDirector() {
        let credits = Credits(cast: Self.cast(1), crew: [Self.crew(1, "Dee", "Director"),
                                                           Self.crew(2, "Ray", "Screenplay")])
        #expect(titles(credits) == ["More from Dee", "Written by Ray", "Starring Lead 0"])
    }

    @Test("a director who also wrote gets one row")
    func auteurGetsOneRow() {
        let credits = Credits(cast: Self.cast(1), crew: [Self.crew(1, "Dee", "Director"),
                                                           Self.crew(1, "Dee", "Writer")])
        #expect(titles(credits) == ["More from Dee", "Starring Lead 0"])
    }

    /// The iPhone took `creators.first` and `writers.first` and then skipped duplicates, so a writer-creator cost
    /// the row a second person could have had.
    @Test("a creator or writer already credited is passed over for the next one")
    func usedPeopleArePassedOver() {
        let credits = Credits(cast: Self.cast(1), crew: [Self.crew(1, "Dee", "Director"),
                                                           Self.crew(1, "Dee", "Writer"), Self.crew(2, "Ray", "Writer")])
        let creators = [Self.crew(1, "Dee", "Creator"), Self.crew(4, "Co", "Creator")]
        #expect(titles(credits, creators: creators)
                == ["More from Dee", "Created by Co", "Written by Ray", "Starring Lead 0"])
    }

    @Test("a lead who directed keeps only the director row, and the next lead takes the actor slot")
    func actorDirector() {
        let credits = Credits(
            cast: [CastMember(id: TMDBID(1), name: "Dee", character: "", profilePath: nil, order: 0)] + Self.cast(3),
            crew: [Self.crew(1, "Dee", "Director")])
        #expect(titles(credits) == ["More from Dee", "Starring Lead 0", "Starring Lead 1", "Starring Lead 2"])
    }

    @Test("a fully credited title is capped, in a fixed order, and the leads give way")
    func capAndOrder() {
        let credits = Credits(cast: Self.cast(6), crew: [Self.crew(2, "Ray", "Story"),
                                                          Self.crew(1, "Dee", "Director")])
        let rows = TitleRelatedRows.personRows(credits: credits, creators: [Self.crew(4, "Co", "Creator")])
        #expect(rows.count == TitleRelatedRows.maxPersonRows)
        #expect(rows.map(\.rowID) == ["director-1", "creator-4", "writer-2", "actor-500", "actor-501"])
    }

    @Test("a title with no director, writer or creator keeps the leads only, and no credits means no rows")
    func noCrewDegrades() {
        #expect(titles(Credits(cast: Self.cast(4), crew: [Self.crew(9, "Pro", "Producer")]))
                == ["Starring Lead 0", "Starring Lead 1", "Starring Lead 2"])
        #expect(titles(Credits(cast: [], crew: [])).isEmpty)
    }

    private static let records = [
        record(3, reaction: .dislike), record(4, watched: true), record(5, reaction: .like),
        record(6, reaction: .dislike, watched: true), record(7),
    ]

    @Test("a disliked title is hidden from the rows under a title whatever Hide Watched says")
    func dislikedAlwaysHidden() {
        for hideWatched in [false, true] {
            let excluded = TitleRelatedRows.excluded(records: Self.records, hideWatched: hideWatched)
            #expect(excluded.isSuperset(of: [MediaIdentifier(3, .movie), MediaIdentifier(6, .movie)]),
                    "hideWatched=\(hideWatched)")
        }
    }

    @Test("with Hide Watched off, watched titles stay on the rows under a title")
    func watchedShownWithSettingOff() {
        let excluded = TitleRelatedRows.excluded(records: Self.records, hideWatched: false)
        #expect(excluded == [MediaIdentifier(3, .movie), MediaIdentifier(6, .movie)])
        #expect(TitleRelatedRows.visible((3...8).map(Self.item), excluded: excluded).map(\.identifier.id.rawValue)
                == [4, 5, 7, 8])
    }

    @Test("with Hide Watched on, watched titles leave the rows under a title too")
    func watchedHiddenWithSettingOn() {
        let excluded = TitleRelatedRows.excluded(records: Self.records, hideWatched: true)
        #expect(excluded == [MediaIdentifier(3, .movie), MediaIdentifier(4, .movie), MediaIdentifier(6, .movie)])
        let kept = TitleRelatedRows.moreLikeThis(
            (1...8).map(Self.item), title: MediaIdentifier(1, .movie), franchise: [MediaIdentifier(2, .movie)],
            excluded: excluded)
        #expect(kept.map(\.identifier.id.rawValue) == [5, 7, 8])
    }

    /// The iPhone blocked only More Like This's first page.
    @Test("You Might Also Like skips the rows above it, More Like This's appended pages included")
    func fanPicksBlocked() {
        let blocked = TitleRelatedRows.fanPicksBlocked(
            title: MediaIdentifier(1, .movie), franchise: [MediaIdentifier(2, .movie)], versions: [Self.item(3)],
            moreLikeThisShown: [MediaIdentifier(4, .movie), MediaIdentifier(40, .movie)])
        #expect(blocked == Set([1, 2, 3, 4, 40].map { MediaIdentifier($0, .movie) }))
    }
}
