import Foundation

/// The wire shapes for the corpus questions — the answers den-atlas gives about the dataset it built, as
/// opposed to the Stremio protocol's own catalog/meta/stream DTOs next door.
///
/// Split from `AddonWire.swift` for the same reason `AddonClient+Index.swift` is split from the client: a
/// stream addon serves none of these. Parsed just as defensively — an addon is untrusted input, so a missing
/// or odd field degrades rather than throws.
extension AddonClient.Wire {
    struct EmbedResponse: Decodable {
        let vector: [Int]
        let dims: Int?
        let model: String?
    }
    /// den-atlas's `/index/similar/…` response: `{"ids":[Int],"total":Int,"mixed":[{type,id}],"mixedTotal":Int}`.
    /// `ids` is the seed's own type only; `mixed` is the same row with films and series together (atlas 0.60.0+),
    /// absent from an older atlas. Each `total` is the whole row, not the page, so a caller knows whether to keep
    /// scrolling; `total` is optional because an atlas from before paging answers only `ids`.
    struct SimilarResponse: Decodable {
        let ids: [Int]
        let total: Int?
        let mixed: [TitleRef]?
        let mixedTotal: Int?
    }
    /// den-atlas's paged `/index/suggest/…` answer. `mixed` is the authoritative page: a corpus card can be
    /// absent from `titles`, so its length—not the drawable-card count—advances the next `skip` cursor.
    struct SuggestResponse: Decodable {
        let titles: [RowCard]
        let mixed: [TitleRef]
        let total: Int
    }
    /// den-atlas's pooled `POST /index/suggest.json` answer. Home reads the mixed pool so films and series
    /// keep the server's shared order.
    struct PooledSuggestResponse: Decodable {
        let pooledMixed: [TitleRef]
    }
    /// den-atlas's optional curated franchise row. `franchise: null` is the normal answer for an old store or
    /// an ungrouped title; members are mixed films and series in seed-era-first release order.
    struct FranchiseResponse: Decodable {
        let franchise: Franchise?
        let members: [RowCard]
    }
    struct Franchise: Decodable {
        let id: String
        let name: String
    }
    /// den-atlas's `/index/taxonomy.json`: the subgenre and mood vocabularies, in the order the rows are
    /// built in. The same arrays the on-device index used to hold, from the service that assigned them.
    struct TaxonomyResponse: Decodable {
        let subgenres: [String]
        let moods: [String]
        let taxonomyVersion: String?
    }
    /// One title in an `/index/row/{movie|series}.json` page — the card a client draws. Everything but
    /// `type`/`id`/`title` is optional: a corpus title with no TMDB card, no IMDb id or no confident
    /// primary genre still belongs in the row, just with less on it.
    struct RowCard: Decodable {
        let type: String
        let id: Int
        let title: String?
        let posterPath: String?
        let year: Int?
        let genreIds: [Int]?
        let primaryGenre: String?
        let imdbId: String?
        let originalLanguage: String?
    }
    /// `{"titles":[…],"total":Int}` — `total` is the whole row, so a caller knows whether to page again.
    /// `coverage` is for the schema page and is not read here.
    struct RowResponse: Decodable {
        let titles: [RowCard]
        let total: Int?
    }
    /// `GET /index/filter/{type}/titles.json` — `{titles, total, order, coverage, ignored, kindsUnavailable?}`.
    /// `coverage` is for a client presenting corpus counts and is not read here.
    struct FilterTitlesResponse: Decodable {
        let titles: [RowCard]
        let total: Int?
        let order: String?
        let ignored: [String]?
        let kindsUnavailable: [String]?
    }
    /// `GET /index/studios/{movie|series}/{id}.json` — `{studios:[{id, name}]}`: the title's iconic studios in
    /// credit order, each once; empty for a title with none (or a store without the studio sections).
    struct StudiosResponse: Decodable {
        let studios: [Studio]
    }
    struct Studio: Decodable {
        let id: String
        let name: String
    }
    /// The two maturity fields added to the existing `/index/title/…` response in Atlas 0.95.0. Every field is
    /// optional so older servers and a malformed individual observation degrade to no presentation data.
    struct TitleMaturityResponse: Decodable {
        let minimumAge: Int?
        let maturityRatings: [MaturityRating]?
        /// Box-local provider observations (Atlas 0.96+); same keys plus `jurisdiction`.
        let runtimeMaturityRatings: [MaturityRating]?
        let eligible: Bool?
    }
    struct MaturityRating: Decodable {
        let authority: String?
        let authorityID: String?
        let rating: String?
        let normalizedAge: Int?
        let assessed: String?
        let runtimeMinutes: Int?
        let format: String?
        let jurisdiction: String?

        private enum CodingKeys: String, CodingKey {
            case authority, authorityID = "authorityId", rating, normalizedAge, assessed, runtimeMinutes, format,
                 jurisdiction
        }
    }
    /// `GET /index/versions/{movie|series}/{id}.json` — `{seed, versions:[card + kind], total}`: the title's other
    /// versions in the order to show them, all of them (the route does not page). `versions` is empty for a title
    /// with none and for a store without the version sections.
    struct VersionsResponse: Decodable {
        let versions: [VersionCard]
    }
    /// A row card with its relation to the seed, `source` or `remake`, in the same object, and — for a member of
    /// a curated franchise atlas brought in with one of its versions (den-atlas#118) — that franchise's row label.
    struct VersionCard: Decodable {
        let card: RowCard
        let kind: String?
        let label: String?
        private enum Keys: String, CodingKey { case kind, group }
        private struct Group: Decodable { let label: String? }
        init(from decoder: any Decoder) throws {
            card = try RowCard(from: decoder)
            let keys = try decoder.container(keyedBy: Keys.self)
            kind = try keys.decodeIfPresent(String.self, forKey: .kind)
            label = try keys.decodeIfPresent(Group.self, forKey: .group)?.label
        }
    }
    /// `GET /index/query.json?q=…` — semantic search in ONE request: atlas embeds the text through the
    /// model that built the corpus, searches both vector spaces and the facets, and answers with the same
    /// card a row carries. `score` and the per-signal breakdown are atlas's own ranking evidence and are
    /// not read here — the order IS the answer.
    struct QueryResponse: Decodable {
        let hits: [RowCard]
    }
    /// The same answer read for how atlas understood the words: `parse`, the people it named, and each hit's
    /// `f.phi` — its facet factor, which drops to `WRONG_TEXT_FACET` or below when the title contradicts a
    /// country, decade or year read from the words. All optional: an older atlas sends less, and a query that
    /// fails to read here is still answered by `QueryResponse`.
    struct QueryReading: Decodable {
        let hits: [Hit]?
        let parse: Parse?
        let people: [Person]?
        struct Hit: Decodable {
            let type: String
            let id: Int
            let f: Signals?
        }
        struct Signals: Decodable {
            let phi: Double?
        }
        struct Parse: Decodable {
            let country: String?
            let decade: Int?
            let yearMin: Int?
            let yearMax: Int?
            let mediaType: String?
            let facetContested: Bool?
            let leftover: String?
        }
        struct Person: Decodable {
            let id: Int?
            let name: String?
        }
    }
    /// `GET /index/facets.json?q=…` — the attribute-search lane ("korean movies", "80s horror"): the titles
    /// matching the facets atlas reads in the query, as ids. Which reading that is belongs to atlas — its own
    /// facet parser, or (den-atlas#76) `/index/query.json`'s answer to the same words — and the TV no longer
    /// parses the query to decide whether to ask (`SearchLane`). `titles` is ids only: this lane's results
    /// are hydrated with everything else the search screen shows.
    struct FacetsResponse: Decodable {
        let titles: [TitleRef]
    }
    struct TitleRef: Decodable {
        let type: String
        let id: Int

        /// nil for a type this app doesn't know.
        var identifier: MediaIdentifier? {
            switch type {
            case "movie": return MediaIdentifier(id: TMDBID(id), mediaType: .movie)
            case "series", "tv": return MediaIdentifier(id: TMDBID(id), mediaType: .tv)
            default: return nil
            }
        }
    }
    /// `POST /index/labels.json` — one entry per asked title, IN ORDER, `null` for a title the corpus
    /// does not describe. The positional null is the whole contract: the request carries the ids, so the
    /// answer does not repeat them.
    struct LabelsResponse: Decodable {
        let labels: [TitleLabels?]
    }
    /// A title's labels, as the store assigned them. `[[label, confidence]]` pairs, decoded positionally.
    struct TitleLabels: Decodable {
        let primaryGenre: String
        let animated: Bool?
        let subgenres: [Scored]
        let moods: [Scored]
    }
    /// `["Heist", 0.9]` — a label and how sure the model was.
    struct Scored: Decodable {
        let label: String
        let confidence: Double
        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            label = try container.decode(String.self)
            confidence = (try? container.decode(Double.self)) ?? 0
        }
    }
}
