import Foundation
// swiftlint:disable file_length

public struct SimklPin: Sendable, Equatable {
    public let userCode: String
    public let verificationURL: String
    public let interval: Int
    public let expiresIn: Int
}

/// PIN device-flow poll outcome. SIMKL signals status in the JSON body (`result`/`message`), not the
/// HTTP code, and its access token **never expires** (no refresh).
public enum SimklAuthStatus: Sendable, Equatable {
    case pending
    case authorized(String)   // access token
    case slowDown
    case failed(String)
}

public enum SimklError: Error, Equatable, Sendable {
    case notConfigured
    case unauthorized
    /// A 429. `retryAfter` is how long SIMKL asked for, in seconds; nil when it didn't say.
    case rateLimited(retryAfter: TimeInterval?)
    case http(Int)
    case decoding(String)
    case transport(String)
    /// The write succeeded, but SIMKL could not resolve some of what it was sent. Carries the buckets and how
    /// many each held — counts only, never the response body.
    case unresolved([String])
}

/// SIMKL last-modified timestamps (`POST /sync/activities`) — gate a pull so only changed categories are
/// fetched (a naive full pull risks a `client_id` suspension; full pull once at connect only).
public struct SimklActivities: Sendable, Equatable {
    public var all: String?
    public var removed: String?
    /// The newest of anime's own category stamps. The journal covers anime alongside movies and shows, but
    /// the fields above name only those two — so without this an anime-only change moves nothing the
    /// delivery preflight's synthesised watermark can see.
    public var anime: Date?
    public let moviesCompleted: Date?
    public let showsCompleted: Date?
    /// Movies plantowatch last-modified.
    public let watchlist: Date?
    /// Shows plantowatch last-modified (the watchlist spans both types).
    public let showsWatchlist: Date?
    /// Ratings last-modified per type — gates the ratings pull (P5, two-way).
    public let moviesRated: Date?
    public let showsRated: Date?
    public init(moviesCompleted: Date?, showsCompleted: Date?, watchlist: Date?, showsWatchlist: Date? = nil,
                moviesRated: Date? = nil, showsRated: Date? = nil) {
        self.moviesCompleted = moviesCompleted
        self.showsCompleted = showsCompleted
        self.watchlist = watchlist
        self.showsWatchlist = showsWatchlist
        self.moviesRated = moviesRated
        self.showsRated = showsRated
    }
}

/// One item from `/sync/all-items` — its tmdb id, SIMKL list `status` (completed / plantowatch / …), and
/// when it was last watched.
public struct SimklItem: Codable, Sendable, Equatable {
    public let id: MediaIdentifier
    public let status: String
    public let lastWatchedAt: Date?
    /// The user's 1–10 rating on this item (from `user_rating` in the all-items payload), if any.
    public let userRating: Int?
    public var userRatedAt: Date?
    public var addedToWatchlistAt: Date?
    public var episodes: [SimklEpisode]?
    public init(id: MediaIdentifier, status: String, lastWatchedAt: Date?, userRating: Int? = nil,
                userRatedAt: Date? = nil, addedToWatchlistAt: Date? = nil, episodes: [SimklEpisode]? = nil) {
        self.id = id
        self.status = status
        self.lastWatchedAt = lastWatchedAt
        self.userRating = userRating
        self.userRatedAt = userRatedAt
        self.addedToWatchlistAt = addedToWatchlistAt
        self.episodes = episodes
    }
}

public struct SimklEpisode: Codable, Sendable, Equatable {
    public var season: Int
    public var episode: Int
    public var at: Date?
}

private struct SimklUserSettings: Decodable {
    struct Account: Decodable {
        let id: String
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) { id = string; return }
            if let number = try? value.decode(Int64.self) { id = String(number); return }
            struct User: Decodable { let id: FlexibleID }
            id = try value.decode(User.self).id.value
        }
    }
    struct FlexibleID: Decodable {
        let value: String
        init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) { self.value = string; return }
            self.value = String(try value.decode(Int64.self))
        }
    }
    let account: Account
    enum CodingKeys: String, CodingKey { case account, user }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // The documented response keeps the stable id in `account.id`; older fixtures and responses
        // exposed the id through `user`, so retain that as a fallback without mistaking profile data
        // (`user.name`, `user.avatar`, …) for an account identity.
        if let account = try values.decodeIfPresent(Account.self, forKey: .account) {
            self.account = account
        } else {
            self.account = try values.decode(Account.self, forKey: .user)
        }
    }
}

/// SIMKL client (TRACK-01 P2) — PIN device auth (`client_id` only, no secret, tokens never expire) and
/// watched-history sync. SIMKL has no real-time scrobble, so "scrobbling" = adding to
/// `/sync/history` on completion. Over the `HTTPClient` seam; contract-tested against fixtures.
///
/// Compliance: SIMKL requires `simkl-api-key` + a `User-Agent` (suspension vector otherwise) and a
/// visible link back to simkl.com (the connect screen provides it).
public final class SimklClient: Sendable {
    private let http: any HTTPClient
    private let clientID: String
    private let userAgent: String
    private let baseURL: URL

    public init(httpClient: any HTTPClient, clientID: String, userAgent: String = "den",
                baseURL: URL = URL(string: "https://api.simkl.com")!) {
        self.http = httpClient
        self.clientID = clientID
        self.userAgent = userAgent
        self.baseURL = baseURL
    }

    // MARK: - PIN device auth

    public func requestPin() async throws -> SimklPin {
        guard !clientID.isEmpty else { throw SimklError.notConfigured }
        let (data, _) = try await send(get("/oauth/pin", query: ["client_id": clientID]), token: nil)
        let wire = try decode(Wire.Pin.self, data)
        return SimklPin(userCode: wire.userCode, verificationURL: wire.verificationUrl,
                        interval: wire.interval ?? 5, expiresIn: wire.expiresIn ?? 900)
    }

    /// Polls for the token. SIMKL returns HTTP 200 with `{result:"OK", access_token}` once authorized, or
    /// `{result:"KO", message:"Authorization pending" | "Slow down"}` while waiting.
    public func pollToken(userCode: String) async -> SimklAuthStatus {
        guard let (data, _) = try? await send(get("/oauth/pin/\(userCode)", query: ["client_id": clientID]), token: nil),
              let wire = try? decode(Wire.PinPoll.self, data) else {
            return .failed("Couldn't reach SIMKL. Check your connection and try again.")
        }
        if let token = wire.accessToken, !token.isEmpty { return .authorized(token) }
        let message = (wire.message ?? "").lowercased()
        if message.contains("slow") { return .slowDown }
        return .pending
    }

    /// Stable account id used by Library v3 receipts and handoffs. SIMKL can rotate credentials, so a
    /// token fingerprint is deliberately not an account identity.
    public func accountID(token: String) async throws -> String {
        let (data, _) = try await send(get("/users/settings"), token: token)
        let wire = try decode(SimklUserSettings.self, data)
        let id = wire.account.id
        guard !id.isEmpty else { throw SimklError.decoding("missing user id") }
        return id
    }

    // MARK: - Watched history (SIMKL's "scrobble" on completion)

    /// Adds items to the user's watched history (`POST /sync/history`). `body` is the SIMKL history shape
    /// (`{movies:[…]}` or `{shows:[{ids, seasons:[{number, episodes:[{number}]}]}]}`).
    public func addToHistory(body: Data, token: String) async throws {
        var request = post("/sync/history")
        request.httpBody = body
        _ = try await send(request, token: token)
    }

    /// Typed watched push (P3) — movies + nested episodes.
    public func addWatched(_ marks: [WatchedMark], token: String) async throws {
        guard let body = Wire.HistoryBody(marks: marks) else { return }
        try await addToHistory(body: Self.encoder.encode(body), token: token)
    }

    /// Remove items from history / a list — SIMKL's un-watch + list-remove are both `/sync/history/remove`
    /// (asymmetric with add-to-list, per the API).
    public func removeWatched(_ marks: [WatchedMark], token: String) async throws {
        guard let body = Wire.HistoryBody(marks: marks) else { return }
        var request = post("/sync/history/remove")
        request.httpBody = try Self.encoder.encode(body)
        _ = try await send(request, token: token)
    }

    // MARK: - Lists (watchlist = `plantowatch`; P3)

    /// `POST /sync/add-to-list` — set a status (`plantowatch` for the watchlist) on movies/shows.
    public func addToList(_ ids: [MediaIdentifier], status: String, token: String) async throws {
        guard let body = Wire.AddToListBody(ids: ids, status: status) else { return }
        var request = post("/sync/add-to-list")
        request.httpBody = try Self.encoder.encode(body)
        _ = try await send(request, token: token)
    }

    // MARK: - Ratings (P5)

    public func syncRatings(_ changes: [RatingChange], token: String) async throws {
        if let body = Wire.RatingsBody(changes: changes.filter { $0.rating != nil }) {
            var request = post("/sync/ratings")
            request.httpBody = try Self.encoder.encode(body)
            _ = try await send(request, token: token)
        }
        if let body = Wire.RatingsIDsBody(ids: changes.filter { $0.rating == nil }.map(\.id)) {
            var request = post("/sync/ratings/remove")
            request.httpBody = try Self.encoder.encode(body)
            _ = try await send(request, token: token)
        }
    }

    // MARK: - Activities-gated pull (P4) — a naive full pull gets the client_id suspended

    /// `POST /sync/activities` → the last-modified timestamps, so the caller only pulls changed categories.
    public func activities(token: String) async throws -> SimklActivities {
        let (data, _) = try await send(post("/sync/activities"), token: token)
        let wire = try decode(Wire.Activities.self, data)
        func date(_ s: String?) -> Date? { s.flatMap { TrackerDate.parse($0) } }
        var result = SimklActivities(moviesCompleted: date(wire.movies?.completed),
                               showsCompleted: date(wire.tvShows?.completed),
                               watchlist: date(wire.movies?.plantowatch),
                               showsWatchlist: date(wire.tvShows?.plantowatch),
                               moviesRated: date(wire.movies?.ratedAt),
                               showsRated: date(wire.tvShows?.ratedAt))
        result.all = wire.all
        result.removed = [wire.movies?.removed, wire.tvShows?.removed, wire.anime?.removed].compactMap { $0 }.max()
        result.anime = [wire.anime?.completed, wire.anime?.plantowatch, wire.anime?.ratedAt].compactMap(date).max()
        return result
    }

    /// Journal preflight and regular sync share this cache feed. Deltas include real episode timestamps;
    /// ID-only enumeration is used only when the server reports a removal.
    /// The episode scope the journal feed asks for. `yes` adds episode rows for shows SIMKL completed in bulk
    /// — synthesized, with approximate dates — and is the only way a snapshot can testify an episode is NOT
    /// watched; `original` is deliberately incomplete for those shows, so it can never authorize an un-watch.
    /// Only `journalSnapshot` reads the episode array, so the approximate dates stay out of the library's own
    /// watch stamps, which come from item-level fields.
    static let episodeScope = "yes"

    func journalItems(type: String? = nil, since: String?, idsOnly: Bool = false, token: String) async throws -> [SimklItem] {
        var query = ["extended": idsOnly ? "ids_only" : "full"]
        if !idsOnly { query["include_all_episodes"] = Self.episodeScope; query["episode_watched_at"] = "yes" }
        if let since { query["date_from"] = since }
        let (data, _) = try await send(get("/sync/all-items" + (type.map { "/" + $0 } ?? ""), query: query), token: token)
        let decoded = try decode(Wire.AllItems.self, data)
        return (decoded.movies ?? []).compactMap { $0.toItem() }
            + (decoded.shows ?? []).compactMap { $0.toItem() }
            + (decoded.anime ?? []).compactMap { $0.toItem() }
    }

    /// `GET /sync/all-items/movies?date_from=…` — the user's movies with per-item status + last-watched.
    /// `dateFrom` nil → the full set (do this **once at connect** only).
    public func allMovies(dateFrom: Date?, token: String) async throws -> [SimklItem] {
        var query: [String: String] = [:]
        if let dateFrom { query["date_from"] = TrackerDate.string(from: dateFrom) }
        let (data, _) = try await send(get("/sync/all-items/movies", query: query), token: token)
        return (try decode(Wire.AllItems.self, data).movies ?? []).compactMap { $0.toItem() }
    }

    /// `GET /sync/all-items/shows?date_from=…` — the user's shows with per-item status (the watchlist
    /// spans movies **and** shows, so a watchlist pull needs both). Show-level, not per-episode.
    public func allShows(dateFrom: Date?, token: String) async throws -> [SimklItem] {
        var query: [String: String] = [:]
        if let dateFrom { query["date_from"] = TrackerDate.string(from: dateFrom) }
        let (data, _) = try await send(get("/sync/all-items/shows", query: query), token: token)
        return (try decode(Wire.AllItems.self, data).shows ?? []).compactMap { $0.toItem() }
    }

    /// Remove movies/shows from the user's lists by bare id (`/sync/history/remove` — SIMKL's list-remove,
    /// asymmetric with add-to-list). Unlike `removeWatched`, this needs no season/episode, so a whole show
    /// leaves the watchlist.
    public func removeFromList(_ ids: [MediaIdentifier], token: String) async throws {
        guard let body = Wire.IDsListBody(ids: ids) else { return }
        var request = post("/sync/history/remove")
        request.httpBody = try Self.encoder.encode(body)
        _ = try await send(request, token: token)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    // MARK: - Transport

    private func get(_ path: String, query: [String: String] = [:]) -> URLRequest {
        var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        return URLRequest(url: comps.url!)
    }

    private func post(_ path: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func send(_ request: URLRequest, token: String?) async throws -> (Data, HTTPURLResponse) {
        var req = request
        req.setValue(clientID, forHTTPHeaderField: "simkl-api-key")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: req)
        } catch {
            throw SimklError.transport(String(describing: error))
        }
        switch response.statusCode {
        case 200...299:
            if request.httpMethod == "POST", request.url?.path.hasPrefix("/sync/") == true,
               request.url?.path != "/sync/activities" {
                let unresolved = try TrackerWriteReceipt.unresolved(data)
                if !unresolved.isEmpty { throw SimklError.unresolved(unresolved) }
            }
            return (data, response)
        case 401: throw SimklError.unauthorized
        case 429: throw SimklError.rateLimited(retryAfter: RetryPolicy.retryAfter(for: response, now: Date()))
        default: throw SimklError.http(response.statusCode)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try decodeJSON(type, from: data) { SimklError.decoding($0) }
    }

    enum Wire {
        struct Pin: Decodable {
            let userCode: String
            let verificationUrl: String
            let interval: Int?
            let expiresIn: Int?
            enum CodingKeys: String, CodingKey {
                case userCode = "user_code", verificationUrl = "verification_url"
                case interval, expiresIn = "expires_in"
            }
        }
        struct PinPoll: Decodable {
            let result: String?
            let accessToken: String?
            let message: String?
            enum CodingKeys: String, CodingKey { case result, accessToken = "access_token", message }
        }

        // MARK: sync payloads (camelCase → snake_case via `encoder`)

        struct TmdbIDs: Encodable { let tmdb: Int }

        /// POST /sync/history(+/remove) — movies by tmdb + watched_at; episodes nested under their show.
        struct HistoryBody: Encodable {
            let movies: [MovieMark]
            let shows: [ShowMark]
            struct MovieMark: Encodable { let ids: TmdbIDs; let watchedAt: String }
            struct ShowMark: Encodable { let ids: TmdbIDs; let seasons: [Season] }
            struct Season: Encodable { let number: Int; let episodes: [Episode] }
            struct Episode: Encodable { let number: Int; let watchedAt: String }
            init?(marks: [WatchedMark]) {
                guard !marks.isEmpty else { return nil }
                var movies: [MovieMark] = []
                // Merge episodes of one show into a single show object (show → season → episodes).
                var byShow: [Int: [Int: [Episode]]] = [:]
                var showOrder: [Int] = []
                for mark in marks {
                    let at = TrackerDate.string(from: mark.watchedAt)
                    let tmdb = mark.item.id.id.rawValue
                    switch mark.item.id.mediaType {
                    case .movie: movies.append(MovieMark(ids: TmdbIDs(tmdb: tmdb), watchedAt: at))
                    case .tv:
                        guard let season = mark.item.season, let episode = mark.item.episode else { continue }
                        if byShow[tmdb] == nil { showOrder.append(tmdb) }
                        byShow[tmdb, default: [:]][season, default: []].append(Episode(number: episode, watchedAt: at))
                    case .person: continue
                    }
                }
                let shows = showOrder.map { tmdb in
                    ShowMark(ids: TmdbIDs(tmdb: tmdb),
                             seasons: (byShow[tmdb] ?? [:]).map { Season(number: $0.key, episodes: $0.value) })
                }
                guard !movies.isEmpty || !shows.isEmpty else { return nil }
                self.movies = movies; self.shows = shows
            }
        }

        /// POST /sync/add-to-list — each item carries `to: <status>`.
        struct AddToListBody: Encodable {
            let movies: [Entry]
            let shows: [Entry]
            struct Entry: Encodable { let to: String; let ids: TmdbIDs }
            init?(ids: [MediaIdentifier], status: String) {
                guard !ids.isEmpty else { return nil }
                movies = ids.filter { $0.mediaType == .movie }.map { Entry(to: status, ids: TmdbIDs(tmdb: $0.id.rawValue)) }
                shows = ids.filter { $0.mediaType == .tv }.map { Entry(to: status, ids: TmdbIDs(tmdb: $0.id.rawValue)) }
                guard !movies.isEmpty || !shows.isEmpty else { return nil }
            }
        }

        /// POST /sync/ratings body.
        struct RatingsBody: Encodable {
            let movies: [Entry]
            let shows: [Entry]
            struct Entry: Encodable { let rating: Int; let ratedAt: String; let ids: TmdbIDs }
            init?(changes: [RatingChange]) {
                guard !changes.isEmpty else { return nil }
                func entry(_ change: RatingChange) -> Entry {
                    Entry(rating: change.rating ?? 0, ratedAt: TrackerDate.string(from: change.ratedAt), ids: TmdbIDs(tmdb: change.id.id.rawValue))
                }
                movies = changes.filter { $0.id.mediaType == .movie }.map(entry)
                shows = changes.filter { $0.id.mediaType == .tv }.map(entry)
                guard !movies.isEmpty || !shows.isEmpty else { return nil }
            }
        }

        /// POST /sync/history/remove for list-removal — bare movie/show ids (no season/episode), so a whole
        /// show leaves the list rather than being silently dropped by the episode-shaped `HistoryBody`.
        struct IDsListBody: Encodable {
            let movies: [Entry]
            let shows: [Entry]
            struct Entry: Encodable { let ids: TmdbIDs }
            init?(ids: [MediaIdentifier]) {
                guard !ids.isEmpty else { return nil }
                movies = ids.filter { $0.mediaType == .movie }.map { Entry(ids: TmdbIDs(tmdb: $0.id.rawValue)) }
                shows = ids.filter { $0.mediaType == .tv }.map { Entry(ids: TmdbIDs(tmdb: $0.id.rawValue)) }
                guard !movies.isEmpty || !shows.isEmpty else { return nil }
            }
        }

        /// POST /sync/ratings/remove body — bare ids.
        struct RatingsIDsBody: Encodable {
            let movies: [Entry]
            let shows: [Entry]
            struct Entry: Encodable { let ids: TmdbIDs }
            init?(ids: [MediaIdentifier]) {
                guard !ids.isEmpty else { return nil }
                movies = ids.filter { $0.mediaType == .movie }.map { Entry(ids: TmdbIDs(tmdb: $0.id.rawValue)) }
                shows = ids.filter { $0.mediaType == .tv }.map { Entry(ids: TmdbIDs(tmdb: $0.id.rawValue)) }
                guard !movies.isEmpty || !shows.isEmpty else { return nil }
            }
        }

        /// One category's last-modified timestamps. Declared alongside `Activities` rather than
        /// inside it: nesting it a fourth level deep trips the lint limit, and the neighbouring
        /// `ItemIDs` is flattened for the same reason.
        struct ActivityCategory: Decodable {
            let removed: String?
            let completed: String?
            let plantowatch: String?
            let ratedAt: String?
            enum CodingKeys: String, CodingKey { case completed, plantowatch, ratedAt = "rated_at", removed = "removed_from_list" }
        }

        /// POST /sync/activities response — last-modified timestamps per category.
        struct Activities: Decodable {
            let all: String?
            let anime: ActivityCategory?
            let movies: ActivityCategory?
            let tvShows: ActivityCategory?
            enum CodingKeys: String, CodingKey { case all, anime, movies, tvShows = "tv_shows" }
        }

        /// GET /sync/all-items/{type} response (flat nesting to stay within the lint limit).
        struct ItemIDs: Decodable {
            let tmdb: Int?
            enum CodingKeys: String, CodingKey { case tmdb }
            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                tmdb = (try? values.decode(Int.self, forKey: .tmdb))
                    ?? (try? values.decode(String.self, forKey: .tmdb)).flatMap(Int.init)
            }
        }
        struct ItemSummary: Decodable { let ids: ItemIDs? }
        struct AllItemMovie: Decodable {
            let userRatedAt: String?
            let addedToWatchlistAt: String?
            let status: String?
            let lastWatchedAt: String?
            let userRating: Int?
            let movie: ItemSummary?
            enum CodingKeys: String, CodingKey {
                case status, lastWatchedAt = "last_watched_at", userRating = "user_rating", movie
                case userRatedAt = "user_rated_at", addedToWatchlistAt = "added_to_watchlist_at"
            }
            func toItem() -> SimklItem? {
                guard let tmdb = movie?.ids?.tmdb else { return nil }
                let date = lastWatchedAt.flatMap { TrackerDate.parse($0) }
                return SimklItem(id: MediaIdentifier(tmdb, .movie), status: status ?? "", lastWatchedAt: date, userRating: userRating,
                                 userRatedAt: userRatedAt.flatMap(TrackerDate.parse), addedToWatchlistAt: addedToWatchlistAt.flatMap(TrackerDate.parse))
            }
        }
        struct AllItemShow: Decodable {
            let userRatedAt: String?
            let addedToWatchlistAt: String?
            let seasons: [JournalSeason]?
            let animeType: String?
            let status: String?
            let lastWatchedAt: String?
            let userRating: Int?
            let show: ItemSummary?
            enum CodingKeys: String, CodingKey {
                case status, lastWatchedAt = "last_watched_at", userRating = "user_rating", show
                case userRatedAt = "user_rated_at", addedToWatchlistAt = "added_to_watchlist_at", seasons, animeType = "anime_type"
            }
            func toItem() -> SimklItem? {
                guard let tmdb = show?.ids?.tmdb else { return nil }
                let date = lastWatchedAt.flatMap { TrackerDate.parse($0) }
                let episodes = seasons?.flatMap { season in
                    (season.episodes ?? []).filter { $0.watched == true || $0.watchedAt != nil }.map {
                        SimklEpisode(season: season.number, episode: $0.number, at: $0.watchedAt.flatMap(TrackerDate.parse))
                    }
                }
                return SimklItem(id: MediaIdentifier(tmdb, animeType == "movie" ? .movie : .tv),
                                 status: status ?? "", lastWatchedAt: date, userRating: userRating,
                                 userRatedAt: userRatedAt.flatMap(TrackerDate.parse),
                                 addedToWatchlistAt: addedToWatchlistAt.flatMap(TrackerDate.parse), episodes: episodes)
            }
        }
        struct JournalSeason: Decodable { let number: Int; let episodes: [JournalEpisode]? }
        struct JournalEpisode: Decodable {
            let number: Int
            let watched: Bool?
            let watchedAt: String?
            enum CodingKeys: String, CodingKey { case number, watched, watchedAt = "watched_at" }
        }
        struct AllItems: Decodable { let movies: [AllItemMovie]?; let shows: [AllItemShow]?; let anime: [AllItemShow]? }
    }
}
