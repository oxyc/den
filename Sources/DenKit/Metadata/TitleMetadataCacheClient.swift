import Foundation

/// Shared title metadata observed by household clients. Provenance distinguishes direct TMDB fields from
/// Atlas's JustWatch-sourced IMDb score; each source remains independently stored for six months.
public actor TitleMetadataCacheClient {
    public enum Source: String, Codable, Sendable {
        case tmdb
        case justWatchIMDb = "justwatch-imdb"
    }

    public struct Metadata: Sendable, Equatable {
        public let rating: Double?
        public let ratingSource: Source?
        public let voteCount: Int?
        public let posterPath: String?
    }

    private struct Ref: Codable { let type: String; let id: Int }
    private struct Fields: Codable { let rating: Double?; let voteCount: Int?; let posterPath: String? }
    private struct Observation: Codable { let type: String; let id: Int; let source: Source; let fields: Fields }
    private struct Observed<T: Codable>: Codable { let value: T; let observedAt: UInt64 }
    private struct StoredFields: Codable {
        let rating: Observed<Double>?
        let voteCount: Observed<Int>?
        let posterPath: Observed<String>?
    }
    private struct Stored: Codable { let type: String; let id: Int; let source: Source; let fields: StoredFields }
    private struct Query: Codable { let titles: [Ref] }
    private struct Publish: Codable { let entries: [Observation] }
    private struct Answer: Codable { let entries: [Stored] }

    private struct Cached {
        let metadata: Metadata
        let expiresAt: UInt64
    }

    private static let retentionMS: UInt64 = 180 * 86_400_000
    private static let publicationRefreshMS: UInt64 = 90 * 86_400_000
    private static let lookupTTLMS: UInt64 = 5 * 60_000
    private static let failedLookupTTLMS: UInt64 = 30_000

    private let http: any HTTPClient
    private let baseURL: URL
    private let member: @Sendable () -> LibraryWire.Keys?
    private let now: @Sendable () -> UInt64
    private var cached: [MediaIdentifier: Cached] = [:]
    private var lookedUp: [MediaIdentifier: UInt64] = [:]
    private var failedAt: [MediaIdentifier: UInt64] = [:]
    private struct LookupFlight { let token: UUID; let task: Task<Void, Never> }
    private var lookupFlights: [MediaIdentifier: LookupFlight] = [:]
    private var pendingLookupIDs = Set<MediaIdentifier>()
    private var scheduledLookup: LookupFlight?
    private var publishing = Set<String>()
    private var publishedAt: [String: UInt64] = [:]

    public init(httpClient: any HTTPClient, baseURL: URL,
                member: @escaping @Sendable () -> LibraryWire.Keys? = { nil }) {
        self.http = httpClient
        self.baseURL = baseURL
        self.member = member
        now = Self.nowMS
    }

    init(httpClient: any HTTPClient, baseURL: URL,
         member: @escaping @Sendable () -> LibraryWire.Keys? = { nil },
         now: @escaping @Sendable () -> UInt64) {
        self.http = httpClient
        self.baseURL = baseURL
        self.member = member
        self.now = now
    }

    public func metadata(for identifier: MediaIdentifier) async -> Metadata? {
        await metadata(for: [identifier])[identifier]
    }

    public func metadata(for identifiers: [MediaIdentifier]) async -> [MediaIdentifier: Metadata] {
        let currentTime = now()
        let unique = Array(Set(identifiers))
        for id in unique where shouldRefresh(id, now: currentTime) {
            lookedUp[id] = nil
            failedAt[id] = nil
            cached[id] = nil
        }
        var flights: [UUID: Task<Void, Never>] = [:]
        for id in unique {
            if let flight = lookupFlights[id] { flights[flight.token] = flight.task }
        }
        let pending = unique.filter {
            lookedUp[$0] == nil && failedAt[$0] == nil && lookupFlights[$0] == nil
        }
        if !pending.isEmpty {
            // Home admits several independent Atlas rows together. Give their actors one display-frame-sized
            // rendezvous so disjoint row IDs become one server query, while overlapping IDs also join it.
            pendingLookupIDs.formUnion(pending)
            if scheduledLookup == nil {
                let token = UUID()
                let task = Task {
                    try? await Task.sleep(for: .milliseconds(8))
                    await self.drainScheduledLookup(token: token)
                }
                scheduledLookup = LookupFlight(token: token, task: task)
            }
            if let scheduledLookup { flights[scheduledLookup.token] = scheduledLookup.task }
        }
        for task in flights.values { await task.value }
        return values(for: identifiers)
    }

    private func drainScheduledLookup(token: UUID) async {
        guard let flight = scheduledLookup, flight.token == token else { return }
        let wanted = Array(pendingLookupIDs)
        pendingLookupIDs.removeAll()
        scheduledLookup = nil
        for id in wanted { lookupFlights[id] = flight }
        // Home's fresh rows ask for ~1,500 titles at once. As 100-title queries sent one after another that was 15
        // round trips before the last poster's rating; at den-edge's limit, a few at a time, it is two.
        let batches = stride(from: 0, to: wanted.count, by: Self.queryLimit).map {
            Array(wanted[$0..<min($0 + Self.queryLimit, wanted.count)])
        }
        _ = await orderedConcurrentMap(batches, maxConcurrent: Self.queryWidth) { batch -> Void? in
            await self.performLookup(batch, token: token)
        }
    }

    /// The most titles den-edge answers in one `/metadata/title/query` (its `MAX_QUERY_TITLES`).
    static let queryLimit = 200
    /// Queries one lookup keeps in flight at once.
    static let queryWidth = 4

    private func performLookup(_ wanted: [MediaIdentifier], token: UUID) async {
        let span = Perf.begin("metadata: title batch")
        var request = URLRequest(url: baseURL.appendingPathComponent("metadata/title/query"))
        request.httpMethod = "POST"
        request.markRateLimitAsAnswer()   // best-effort: see `publish`
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(Query(titles: wanted.map {
            Ref(type: $0.mediaType.pathSegment, id: $0.id.rawValue)
        }))
        guard let (data, response) = try? await http.data(for: request), response.statusCode == 200,
              let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            let failed = now()
            for id in wanted {
                failedAt[id] = failed
                if lookupFlights[id]?.token == token { lookupFlights[id] = nil }
            }
            Perf.end(span, "\(wanted.count) id(s), failed")
            return
        }
        let receivedAt = now()
        for id in wanted {
            lookedUp[id] = receivedAt
            failedAt[id] = nil
            cached[id] = nil
        }
        let wantedSet = Set(wanted)
        var observed: [MediaIdentifier: [Stored]] = [:]
        for entry in answer.entries {
            guard let type = MediaType(rawValue: entry.type) else { continue }
            let id = MediaIdentifier(entry.id, type)
            guard wantedSet.contains(id) else { continue }
            observed[id, default: []].append(entry)
        }
        for (id, entries) in observed {
            if let value = Self.metadata(in: entries, now: receivedAt) { cached[id] = value }
        }
        for id in wanted where lookupFlights[id]?.token == token { lookupFlights[id] = nil }
        Perf.end(span, "\(wanted.count) id(s), \(observed.count) answer(s)")
    }

    /// An answer this device got from TMDB itself, with its own key. One through den-edge's TMDB proxy is not
    /// sent: den-edge records every answer it fetches or revalidates.
    func observeTMDB(path: String, data: Data) async {
        await publish(Self.tmdbObservations(path: path, data: data))
    }

    public func observeAtlas(_ items: [AddonCatalogItem]) async {
        let entries = items.compactMap { item -> Observation? in
            guard let id = item.moviedbID, id > 0, let rating = item.imdbRating,
                  rating.isFinite, rating > 0, rating <= 10 else { return nil }
            return Observation(type: item.type.pathSegment, id: id, source: .justWatchIMDb,
                               fields: Fields(rating: rating, voteCount: nil, posterPath: nil))
        }
        await publish(Array(entries.prefix(100)))
    }

    private func publish(_ observations: [Observation]) async {
        guard let keys = member() else { return }
        let observedAt = now()
        let entries = observations.filter {
            let key = Self.key($0)
            guard !publishing.contains(key) else { return false }
            guard let previous = publishedAt[key], observedAt >= previous else { return true }
            return observedAt - previous >= Self.publicationRefreshMS
        }
        guard !entries.isEmpty else { return }
        let keysBeingPublished = Set(entries.map(Self.key))
        publishing.formUnion(keysBeingPublished)
        defer { publishing.subtract(keysBeingPublished) }
        var request = URLRequest(url: baseURL.appendingPathComponent("metadata/title"))
        request.httpMethod = "PUT"
        // A best-effort write that bursts at launch: den-edge may rate-limit it, and a dropped publish is retried
        // by the next observation. A 429 here must not hold the whole den-edge host, which would fail every
        // other request to it — the key probes, the library pull, TMDB — with `circuitOpen`.
        request.markRateLimitAsAnswer()
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("\(keys.id):\(keys.member)", forHTTPHeaderField: "x-den-library-member")
        request.httpBody = try? JSONEncoder().encode(Publish(entries: entries))
        guard let (_, response) = try? await http.data(for: request),
              (200..<300).contains(response.statusCode) else { return }
        for key in keysBeingPublished { publishedAt[key] = observedAt }
    }

    private func values(for identifiers: [MediaIdentifier]) -> [MediaIdentifier: Metadata] {
        // Callers may name a title twice (a row that lists it twice); both entries resolve to the same value.
        Dictionary(identifiers.compactMap { id in cached[id].map { (id, $0.metadata) } },
                   uniquingKeysWith: { first, _ in first })
    }

    private func shouldRefresh(_ id: MediaIdentifier, now: UInt64) -> Bool {
        let lookupExpired = lookedUp[id].map { now >= $0 + Self.lookupTTLMS } ?? false
        let failureExpired = failedAt[id].map { now >= $0 + Self.failedLookupTTLMS } ?? false
        let metadataExpired = cached[id].map { now >= $0.expiresAt } ?? false
        return lookupExpired || failureExpired || metadataExpired
    }

    private static func valid<T>(_ field: Observed<T>?, now: UInt64,
                                 value: (T) -> Bool) -> (value: T, observedAt: UInt64)? {
        guard let field, field.observedAt <= now, now - field.observedAt < retentionMS,
              value(field.value) else { return nil }
        return (field.value, field.observedAt)
    }

    private static func metadata(in entries: [Stored], now: UInt64) -> Cached? {
        let ratings = entries.compactMap { entry in
            valid(entry.fields.rating, now: now) { $0.isFinite && $0 > 0 && $0 <= 10 }
                .map { ($0.value, entry.source, $0.observedAt) }
        }
        let rating = ratings.max { $0.2 < $1.2 }
        let tmdb = entries.filter { $0.source == .tmdb }
        let votes = tmdb.compactMap { valid($0.fields.voteCount, now: now) { $0 >= 0 } }.max { $0.observedAt < $1.observedAt }
        let poster = tmdb.compactMap {
            valid($0.fields.posterPath, now: now) { $0.hasPrefix("/") && !$0.contains("..") && $0.count <= 256 }
        }.max { $0.observedAt < $1.observedAt }
        let expiries = [rating?.2, votes?.observedAt, poster?.observedAt].compactMap { $0 }.map { $0 + retentionMS }
        guard let expiresAt = expiries.min() else { return nil }
        return Cached(metadata: Metadata(rating: rating?.0, ratingSource: rating?.1,
                                         voteCount: votes?.value, posterPath: poster?.value),
                      expiresAt: expiresAt)
    }

    private static func nowMS() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
    }

    private static func valid(rating: Double?, votes: Int?, poster: String?) -> Bool {
        let hasValue = rating != nil || votes != nil || poster != nil
        let ratingOK = rating.map { $0.isFinite && $0 > 0 && $0 <= 10 } ?? true
        let votesOK = votes.map { $0 >= 0 } ?? true
        let posterOK = poster.map { $0.hasPrefix("/") && !$0.contains("..") && $0.count <= 256 } ?? true
        return hasValue && ratingOK && votesOK && posterOK
    }

    private static func key(_ entry: Observation) -> String {
        let fields = "\(entry.fields.rating?.description ?? "-"):\(entry.fields.voteCount?.description ?? "-")"
        return "\(entry.type):\(entry.id):\(entry.source.rawValue):\(fields):\(entry.fields.posterPath ?? "-")"
    }

    private static func tmdbObservations(path: String, data: Data) -> [Observation] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let fixed = path.split(separator: "/").first(where: { $0 == "movie" || $0 == "tv" }).map(String.init)
        var objects: [[String: Any]] = []
        if fixed != nil, json["id"] != nil { objects.append(json) }
        if let results = json["results"] as? [[String: Any]] { objects.append(contentsOf: results) }
        var seen = Set<String>()
        return objects.compactMap { item in
            let type = fixed ?? item["media_type"] as? String
            guard let type, type == "movie" || type == "tv", let id = item["id"] as? Int, id > 0,
                  seen.insert("\(type):\(id)").inserted else { return nil }
            let rawRating = item["vote_average"] as? Double
            let rating = rawRating.flatMap { $0.isFinite && $0 > 0 && $0 <= 10 ? $0 : nil }
            let rawVotes = item["vote_count"] as? Int
            let votes = rawVotes.flatMap { $0 >= 0 ? $0 : nil }
            let rawPoster = item["poster_path"] as? String
            let poster = rawPoster.flatMap { $0.hasPrefix("/") && !$0.contains("..") && $0.count <= 256 ? $0 : nil }
            guard valid(rating: rating, votes: votes, poster: poster) else { return nil }
            return Observation(type: type, id: id, source: .tmdb,
                               fields: Fields(rating: rating, voteCount: votes, posterPath: poster))
        }
    }
}
