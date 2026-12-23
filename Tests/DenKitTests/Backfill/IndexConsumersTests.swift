import Foundation
import Testing
@testable import DenKit

/// DT-E — the index consumers: category rows, related-as-complement, primary-genre-from-index.
@Suite("Index consumers (DT-E)")
struct IndexConsumersTests {
    private func record(_ id: Int, _ primary: String, sub: [String] = [], mood: [String] = []) -> IndexRecord {
        IndexRecord(tmdbId: id, mediaType: "movie", primaryGenre: primary,
                    subgenres: sub.map { LabelConfidence(label: $0, confidence: 0.9) },
                    moods: mood.map { LabelConfidence(label: $0, confidence: 0.8) }, source: .llm)
    }

    private func item(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                  posterPath: nil, backdropPath: nil, voteAverage: 7, releaseDate: nil)
    }

    // AC2 — "More Like This" is the UNION of TMDB recs + ANN; TMDB is never dropped; self + seen excluded.
    @Test("related complements TMDB (union, TMDB never dropped, excludes seen/self)")
    func test_related_complementsTMDB() {
        let tmdb = [item(10), item(11), item(12)]       // behavioral spine
        let ann = [item(11), item(20), item(21)]        // ANN (11 overlaps → de-duped)
        let related = RelatedRows.union(tmdb: tmdb, ann: ann,
                                        excludingSeen: [MediaIdentifier(20, .movie)],   // 20 already seen
                                        selfID: MediaIdentifier(99, .movie))
        let ids = related.map { $0.identifier.id.rawValue }
        #expect(Array(ids.prefix(3)) == [10, 11, 12])    // every TMDB rec kept, in order, first
        #expect(ids.contains(21))                        // ANN-only neighbor added
        #expect(!ids.contains(20))                       // seen excluded
        #expect(ids.filter { $0 == 11 }.count == 1)      // de-duped
        // Self is never included even if TMDB returns it.
        let withSelf = RelatedRows.union(tmdb: [item(99), item(10)], ann: [], selfID: MediaIdentifier(99, .movie))
        #expect(!withSelf.contains { $0.identifier.id.rawValue == 99 })
    }

    /// A labels snapshot, as `AtlasIndex.snapshot()` hands one over.
    private func snapshot(_ records: [IndexRecord]) -> [MediaIdentifier: IndexRecord] {
        records.reduce(into: [:]) { out, record in
            let type: MediaType = record.mediaType == "tv" ? .tv : .movie
            out[MediaIdentifier(id: TMDBID(record.tmdbId), mediaType: type)] = record
        }
    }

    // AC7 — a labelled Crime+Drama title resolves to its primaryGenre (Crime); IDF is the fallback.
    @Test("primary genre comes from the corpus, IDF fallback when unlabelled")
    func test_primaryGenre_fromIndex() {
        let labels = snapshot([record(500, "Crime", sub: ["Crime Thriller"])])
        let movie = { MediaIdentifier(id: TMDBID($0), mediaType: MediaType.movie) }
        // Labelled → the authoritative label.
        #expect(IndexPrimaryGenre.resolve(movie(500), carried: nil, genreIDs: [18, 80],
                                          labels: labels) == "Crime")
        // Unlabelled title → IDF heuristic over [Drama, Crime] still leans Crime.
        #expect(IndexPrimaryGenre.resolve(movie(999), carried: nil, genreIDs: [18, 80],
                                          labels: labels) == "Crime")
        // Nothing fetched at all — an unreachable atlas — → IDF fallback.
        #expect(IndexPrimaryGenre.resolve(movie(999), carried: nil, genreIDs: [18, 35],
                                          labels: [:]) == "Comedy")
        // A card that carries its own label needs no snapshot at all: this is what an atlas row supplies.
        #expect(IndexPrimaryGenre.resolve(movie(999), carried: "Western", genreIDs: [18, 35],
                                          labels: [:]) == "Western")
    }

    @Test("genre shelves require the resolved primary genre, not a secondary TMDB label")
    func test_primaryGenre_shelfMembership() {
        let moana = MediaItem(identifier: MediaIdentifier(277834, .movie), title: "Moana", overview: "",
                              posterPath: nil, backdropPath: nil, voteAverage: 7.6, releaseDate: nil,
                              genreIDs: [12, 35, 10751, 16])
        #expect(IndexPrimaryGenre.resolveID(moana.identifier, carried: nil, genreIDs: moana.genreIDs,
                                            labels: [:]) == 16)
        #expect(!IndexPrimaryGenre.matches(moana, genreID: 35, labels: [:]))
        #expect(IndexPrimaryGenre.matches(moana, genreID: 16, labels: [:]))

        // The corpus's classified primary label wins where available; the rarity rule is only a fallback.
        let labels = snapshot([record(277834, "Adventure")])
        #expect(IndexPrimaryGenre.matches(moana, genreID: 12, labels: labels))
        #expect(!IndexPrimaryGenre.matches(moana, genreID: 16, labels: labels))

        // TMDB ids are namespaced by type. A movie and a series may share an id without borrowing each
        // other's classification.
        let collision = snapshot([
            record(277834, "Adventure"),
            IndexRecord(tmdbId: 277834, mediaType: "tv", primaryGenre: "Comedy",
                        subgenres: [], moods: [], source: .llm),
        ])
        #expect(IndexPrimaryGenre.matches(moana, genreID: 12, labels: collision))
        #expect(IndexPrimaryGenre.resolve(MediaIdentifier(277834, .tv), carried: nil, genreIDs: [18, 35],
                                          labels: collision) == "Comedy")
    }
}
