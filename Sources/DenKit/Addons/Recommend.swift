import Foundation

public enum BillboardSurface: String, Sendable, Encodable { case home, movies, series }

public enum BillboardTaste {
    /// How far back the library speaks for taste. Ranked against the whole history, a household's years-old titles
    /// (and a second viewer's) outweighed what it watches now, and the billboard did no better than the shared order
    /// for everyone. A library with nothing that recent is sent whole.
    public static let window: TimeInterval = 180 * 86_400

    /// How long a kept personal ranking may open the next launch before the shared one does instead.
    public static let keptFor: TimeInterval = 86_400

    /// Whether a personal ranking made `at` may still open the billboard `now`: under a day old, and not from the future.
    public static func isFresh(_ at: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(at)
        return age >= 0 && age < keptFor
    }

    /// `next` in place of every slide after `visible`, the one on screen. It and the slides before it stay where they
    /// are, so nothing moves under the viewer; `next` follows, less what they already show. With nothing on screen
    /// (or a `visible` no longer among `shown`), `next` is the whole billboard.
    public static func swapAfter(_ shown: [MediaItem], visible: MediaIdentifier?,
                                 next: [MediaItem]) -> [MediaItem] {
        let at = visible.flatMap { id in shown.firstIndex { $0.identifier == id } } ?? -1
        let kept = Array(shown.prefix(at + 1))
        let keys = Set(kept.map(\.identifier))
        return kept + next.filter { !keys.contains($0.identifier) }
    }

    public static func weight(status: WatchStatus, reaction: Reaction?) -> Double {
        if reaction == .dislike { return -1.5 }
        let seen: Double = switch status {
        case .watched, .inProgress: 1
        case .watchlist: 0.6
        case .none: 0
        }
        let said: Double = switch reaction {
        case .love: 1
        case .like: 0.5
        default: 0
        }
        return seen + said
    }
}

/// den-atlas's `POST /recommend` for a library's billboard: the shared pool, ranked against what the library says about
/// taste. Den Web asks the same (`recommendBody` in den-edge `web/src/lib/recommend.ts`); the field names are atlas's
/// `Request`. The web's relay adds TMDB's trending and current-release lists as `candidates` (den-edge
/// `billboard.rs`); the TV asks atlas directly, so it offers those lists itself.
public struct RecommendRequest: Encodable, Sendable, Equatable {
    /// What TMDB or the library said about a title. atlas reads it only for a title it knows nothing about itself,
    /// and keeps none of it.
    public struct Hint: Encodable, Sendable, Equatable {
        public let title: String?
        public let year: Int?
        public let releaseDate: String?
        public let genreIds: [Int]?
        public let originalLanguage: String?
        public let popularity: Double?
        public let rating: Double?
        public let votes: Int?
        public let adult: Bool?

        public init(_ item: MediaItem) {
            title = item.title.isEmpty ? nil : item.title
            year = item.year
            releaseDate = item.releaseDate.map(TMDBDate.day)
            genreIds = item.genreIDs.isEmpty ? nil : item.genreIDs
            originalLanguage = item.originalLanguage
            popularity = item.popularity > 0 ? item.popularity : nil
            // Only a TMDB score is a hint; an IMDb score atlas sent is never handed back as TMDB's.
            rating = item.ratingSource == .tmdb && item.voteAverage > 0 && item.voteAverage <= 10
                ? item.voteAverage : nil
            votes = rating == nil ? nil : item.voteCount.flatMap { $0 >= 0 ? $0 : nil }
            adult = item.adult
        }

        /// What the library's display cache holds: title and year let atlas embed a title outside its corpus.
        init?(_ record: LibraryRecord) {
            guard !record.title.isEmpty || !record.genreIDs.isEmpty else { return nil }
            title = record.title.isEmpty ? nil : record.title
            year = record.year
            genreIds = record.genreIDs.isEmpty ? nil : record.genreIDs
            releaseDate = nil; originalLanguage = nil; popularity = nil; rating = nil; votes = nil; adult = nil
        }
    }

    public struct Ref: Encodable, Sendable, Equatable {
        public let type: String
        public let id: Int
    }

    public struct LibraryEntry: Encodable, Sendable, Equatable {
        public let type: String
        public let id: Int
        public let weight: Double
        /// When the title was last touched, in milliseconds since 1970.
        public let at: Double
        public let hint: Hint?
    }

    public struct Offered: Encodable, Sendable, Equatable {
        public let type: String
        public let id: Int
        /// Its place in its list, and the list's length, when that list is a ranking.
        public let rank: Int?
        public let of: Int?
        public let hint: Hint
    }

    /// A TMDB list offered as candidates, and whether it is itself a ranking (trending), so a place in it says something.
    public struct OfferedList: Sendable {
        public let items: [MediaItem]
        public let ranked: Bool

        public init(items: [MediaItem], ranked: Bool) {
            self.items = items
            self.ranked = ranked
        }
    }

    /// The household's hide rules. Hide-watched and missing artwork stay with the client, applied as it draws.
    public struct Hide: Encodable, Sendable, Equatable {
        public let minYear: Int?
        public let genres: [Int]
        public let languages: [String]
        public let anime: Bool

        public init(minYear: Int?, genres: [Int], languages: [String], anime: Bool) {
            self.minYear = minYear; self.genres = genres; self.languages = languages; self.anime = anime
        }
    }

    public struct Service: Encodable, Sendable, Equatable {
        public let id: Int
        public let country: String
    }

    /// The most atlas takes of each (`MAX_*` in its `recommend.rs`); a request over one is refused outright.
    static let maxLibrary = 5000
    static let maxOwned = 10_000
    static let maxCandidates = 2000
    static let maxServices = 64

    public let version = 1
    public let surface: BillboardSurface
    /// RFC 3339, UTC.
    public let now: String
    /// Only new titles (den-atlas 0.91.0+): released lately, due soon, or an older series' new season. Left out of
    /// the body when off.
    public let fresh: Bool?
    public let services: [Service]
    /// The library's titles touched within `BillboardTaste.window`, most recent first.
    public let library: [LibraryEntry]
    /// Every title the library holds, whatever its status: never a slide.
    public let owned: [Ref]
    public let hide: Hide
    public let candidates: [Offered]

    /// `records` are the library's active records. Past atlas's caps, the most recently touched library titles go.
    public init(surface: BillboardSurface, now: Date, fresh: Bool, services: some Collection<ServicePick>,
                records: [LibraryRecord], hide: Hide, lists: [OfferedList]) {
        self.surface = surface
        self.now = ISO8601DateFormatter().string(from: now)
        self.fresh = fresh ? true : nil
        self.services = services.sorted().prefix(Self.maxServices)
            .map { Service(id: $0.serviceID, country: $0.country) }
        let titles = records.compactMap { record in Self.atlasType(record.id.mediaType).map { (record, $0) } }
        let weighted = titles.compactMap { record, type -> LibraryEntry? in
            let weight = BillboardTaste.weight(status: record.status.value, reaction: record.reaction.value)
            guard weight != 0 else { return nil }
            return LibraryEntry(type: type, id: record.id.id.rawValue, weight: weight,
                                at: max(record.progress.at, record.addedAt).timeIntervalSince1970 * 1000,
                                hint: Hint(record))
        }
        let since = now.addingTimeInterval(-BillboardTaste.window).timeIntervalSince1970 * 1000
        let recent = weighted.filter { $0.at >= since }
        library = Array((recent.isEmpty ? weighted : recent).sorted { $0.at > $1.at }.prefix(Self.maxLibrary))
        owned = titles.prefix(Self.maxOwned).map { Ref(type: $0.1, id: $0.0.id.id.rawValue) }
        self.hide = hide
        candidates = Array(lists
            .flatMap { list -> [Offered] in
                let typed = list.items.compactMap { item in Self.atlasType(item.mediaType).map { (item, $0) } }
                return typed.enumerated().map { rank, entry in
                    Offered(type: entry.1, id: entry.0.tmdbID.rawValue,
                            rank: list.ranked ? rank : nil, of: list.ranked ? typed.count : nil,
                            hint: Hint(entry.0))
                }
            }
            .prefix(Self.maxCandidates))
    }

    /// What atlas calls a type; nil for what it doesn't rank.
    static func atlasType(_ type: MediaType) -> String? {
        switch type {
        case .movie: "movie"
        case .tv: "series"
        case .person: nil
        }
    }
}

public struct RecommendWhy: Codable, Sendable, Equatable {
    public let score: Double
    public let fit: Double
    public let similar: Double?
    public let profile: Double
    public let people: Double
    public let confidence: Double
    public let fresh: Double
    public let arrived: Double
    public let quality: Double
    public let buzz: Double
    public let reason: String?

    public init(score: Double, fit: Double, similar: Double? = nil, profile: Double, people: Double,
                confidence: Double, fresh: Double, arrived: Double, quality: Double, buzz: Double,
                reason: String? = nil) {
        self.score = score; self.fit = fit; self.similar = similar; self.profile = profile; self.people = people
        self.confidence = confidence; self.fresh = fresh; self.arrived = arrived; self.quality = quality
        self.buzz = buzz; self.reason = reason
    }

    public var explanation: String? {
        switch reason {
        case "similar": "Similar to what you watch"
        case "profile": "Fits your viewing taste"
        case "people": "Cast and creators you like"
        case "franchise": "From a franchise you like"
        case "arrived": "New on streaming"
        case "recent": "Recently released"
        case "upcoming": "Coming soon"
        case "timely": "New or coming soon"
        case "new_season": "New season"
        case "quality": "Highly rated"
        case "buzz": "Popular now"
        default: nil
        }
    }
}

public struct RecommendAnswer: Sendable, Equatable {
    public let slides: [MediaIdentifier]
    public let reasons: [MediaIdentifier: RecommendWhy]
    public let unjudged: [MediaIdentifier]

    public init(slides: [MediaIdentifier], reasons: [MediaIdentifier: RecommendWhy] = [:],
                unjudged: [MediaIdentifier] = []) {
        self.slides = slides; self.reasons = reasons; self.unjudged = unjudged
    }

}

extension AddonClient {
    /// den-atlas's shared billboard, ranked once per surface and UTC day and cacheable by every HTTP layer. With `fresh`
    /// (den-atlas 0.91.0+), the pool of only new titles, which atlas ranks and caches apart. The active profile's
    /// policy rides in the query, so a restricted profile's pool is its own address and its own cache entry.
    public func billboard(
        _ surface: BillboardSurface, serviceID: Int? = nil, fresh: Bool = false, day: Date = Date()
    ) async throws -> RecommendAnswer {
        let scope = serviceID.map { "service/\($0)" } ?? surface.rawValue
        var components = URLComponents(
            url: baseURL.appendingPathComponent("recommend/\(scope).json"), resolvingAgainstBaseURL: false)
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        components?.queryItems = withPolicy([URLQueryItem(name: "day", value: formatter.string(from: day))]
            + (fresh ? [URLQueryItem(name: "fresh", value: "1")] : []))
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        return try decode(Wire.RecommendResponse.self, data).answer
    }

    /// den-atlas `POST /recommend` — the billboard ranked against a library (`RecommendRequest`). The body names the
    /// household's library, so it goes only where every addon call may: https, or the LAN.
    public func recommend(_ body: RecommendRequest) async throws -> RecommendAnswer {
        let url = baseURL.appendingPathComponent("recommend")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Atlas reads the policy from this body, not the query, and applies it to the whole pool - the library's
        // candidates and the client's own offered lists included - before it ranks.
        let encoded = try JSONEncoder().encode(body)
        let policyFields = policy.bodyFields
        if policyFields.isEmpty {
            request.httpBody = encoded
        } else {
            guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
                throw AddonError.invalidManifest
            }
            object.merge(policyFields) { _, policy in policy }
            request.httpBody = try JSONSerialization.data(withJSONObject: object)
        }
        let (data, _) = try await send(request, maxBytes: 1024 * 1024)
        return try decode(Wire.RecommendResponse.self, data).answer
    }
}

extension AddonClient.Wire {
    struct RecommendResponse: Decodable {
        struct Slide: Decodable {
            let type: String?
            let id: Int?
            let why: RecommendWhy?
            enum CodingKeys: String, CodingKey { case type, id, why }
            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                type = try values.decodeIfPresent(String.self, forKey: .type)
                id = try values.decodeIfPresent(Int.self, forKey: .id)
                why = try? values.decode(RecommendWhy.self, forKey: .why)
            }
        }
        let slides: [Slide]
        let unjudged: [Slide]?
        var answer: RecommendAnswer {
            func identifier(_ slide: Slide) -> MediaIdentifier? {
                guard let id = slide.id else { return nil }
                switch slide.type {
                case "movie": return MediaIdentifier(id, .movie)
                case "series", "tv": return MediaIdentifier(id, .tv)
                default: return nil
                }
            }
            let picked = slides.compactMap { slide in identifier(slide).map { ($0, slide.why) } }
            let reasons = Dictionary(picked.compactMap { id, why in why.map { (id, $0) } },
                                     uniquingKeysWith: { first, _ in first })
            return RecommendAnswer(slides: picked.map(\.0), reasons: reasons,
                                   unjudged: (unjudged ?? []).compactMap(identifier))
        }
    }
}
