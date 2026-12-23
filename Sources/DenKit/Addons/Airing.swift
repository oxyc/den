import Foundation

/// When a series' episodes come out, as den-atlas answers `GET /airing/tv/{tmdbId}`: TVmaze's schedule, which
/// dates a streaming episode by the day the service releases it, where TMDB dates it by the broadcaster's slot.
/// `source` is "tmdb" when TVmaze has no show and atlas answered from TMDB itself.
public struct SeriesAiring: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case running, ended, tbd, development, unknown

        public init(from decoder: any Decoder) throws {
            self = Status(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    /// One episode's release. `date` is a calendar date (midnight UTC, as `TMDBDate` parses one); a streaming
    /// episode has no hour, and a broadcast one may carry its local `time` in `zone`.
    public struct Episode: Codable, Sendable, Equatable {
        public let season: Int
        public let episode: Int
        public let name: String?
        public let date: Date
        public let time: String?
        public let zone: String?

        public init(season: Int, episode: Int, name: String? = nil, date: Date, time: String? = nil,
                    zone: String? = nil) {
            self.season = season; self.episode = episode; self.name = name; self.date = date
            self.time = time; self.zone = zone
        }

        enum CodingKeys: String, CodingKey { case season, episode, name, date, time, zone }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            season = try values.decode(Int.self, forKey: .season)
            episode = try values.decode(Int.self, forKey: .episode)
            name = try values.decodeIfPresent(String.self, forKey: .name)
            let day = try values.decode(String.self, forKey: .date)
            guard let parsed = TMDBDate.parse(day) else {
                throw DecodingError.dataCorruptedError(forKey: .date, in: values, debugDescription: "not a date: \(day)")
            }
            date = parsed
            time = try values.decodeIfPresent(String.self, forKey: .time)
            zone = try values.decodeIfPresent(String.self, forKey: .zone)
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(season, forKey: .season)
            try values.encode(episode, forKey: .episode)
            try values.encodeIfPresent(name, forKey: .name)
            try values.encode(TMDBDate.day(date), forKey: .date)
            try values.encodeIfPresent(time, forKey: .time)
            try values.encodeIfPresent(zone, forKey: .zone)
        }

        public var coord: EpisodeCoord { EpisodeCoord(season: season, episode: episode) }
    }

    /// The first episode of the next or current season.
    public struct Premiere: Codable, Sendable, Equatable {
        public let season: Int
        public let date: Date

        public init(season: Int, date: Date) { self.season = season; self.date = date }

        enum CodingKeys: String, CodingKey { case season, date }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            season = try values.decode(Int.self, forKey: .season)
            let day = try values.decode(String.self, forKey: .date)
            guard let parsed = TMDBDate.parse(day) else {
                throw DecodingError.dataCorruptedError(forKey: .date, in: values, debugDescription: "not a date: \(day)")
            }
            date = parsed
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(season, forKey: .season)
            try values.encode(TMDBDate.day(date), forKey: .date)
        }
    }

    public let source: String
    public let status: Status
    /// The web channel or network, e.g. "Paramount+"; nil when unknown.
    public let service: String?
    public let next: Episode?
    public let previous: Episode?
    /// The next 14 days' episodes.
    public let upcoming: [Episode]
    public let seasonPremiere: Premiere?

    public init(source: String = "tvmaze", status: Status, service: String?, next: Episode?, previous: Episode?,
                upcoming: [Episode] = [], seasonPremiere: Premiere? = nil) {
        self.source = source; self.status = status; self.service = service; self.next = next
        self.previous = previous; self.upcoming = upcoming; self.seasonPremiere = seasonPremiere
    }

    enum CodingKeys: String, CodingKey { case source, status, service, next, previous, upcoming, seasonPremiere }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        source = try values.decodeIfPresent(String.self, forKey: .source) ?? "tvmaze"
        status = try values.decodeIfPresent(Status.self, forKey: .status) ?? .unknown
        service = try values.decodeIfPresent(String.self, forKey: .service)
        // One malformed episode leaves the rest of the answer usable.
        next = try? values.decodeIfPresent(Episode.self, forKey: .next)
        previous = try? values.decodeIfPresent(Episode.self, forKey: .previous)
        upcoming = (try? values.decodeIfPresent([Lenient<Episode>].self, forKey: .upcoming))?
            .compactMap(\.value) ?? []
        seasonPremiere = try? values.decodeIfPresent(Premiere.self, forKey: .seasonPremiere)
    }

    /// Every episode this answer dates, without repeats.
    var episodes: [Episode] {
        var seen = Set<EpisodeCoord>()
        return ([previous, next].compactMap { $0 } + upcoming).filter { seen.insert($0.coord).inserted }
    }

    /// The date atlas gives this episode, or nil when it doesn't name it. A season premiere names episode 1.
    public func date(season: Int, episode: Int) -> Date? {
        if let known = episodes.first(where: { $0.season == season && $0.episode == episode }) { return known.date }
        if episode == 1, let premiere = seasonPremiere, premiere.season == season { return premiere.date }
        return nil
    }

    /// The show's standing for its detail page: "Ended" once TVmaze says so, "Returning" while it runs.
    public var standing: Standing? {
        switch status {
        case .ended: .ended
        case .running: .returning
        case .tbd, .development, .unknown: nil
        }
    }

    public enum Standing: Sendable, Equatable { case ended, returning }

    /// `episodes` with atlas's date (and the service) in place of TMDB's wherever atlas names the episode. Every
    /// reader of an episode's air date — the episode list, `AirWindow`, binge's next episode, season downloads —
    /// reads it from episodes passed through here, so one date decides them all.
    public func applied(to episodes: [ListedEpisode]) -> [ListedEpisode] {
        episodes.map { episode in
            guard let date = date(season: episode.seasonNumber, episode: episode.episodeNumber) else { return episode }
            return episode.releasing(on: date, service: service)
        }
    }

    fileprivate struct Lenient<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: any Decoder) throws { value = try? T(from: decoder) }
    }
}

public enum AiringError: Error, Equatable, Sendable {
    /// atlas is still looking the series up for the first time; ask again later.
    case pending
}

/// The Atlas authority an airing answer belongs to. `revision` is the caller's add-on/config revision: the same
/// canonical address after a capability replacement is still a new authority and must not inherit its predecessor's
/// settled answers. Canonicalizing here also makes spelling-only URL differences share one cache and one in-flight
/// request.
public struct AiringProvider: Hashable, Sendable {
    public let baseURL: URL
    public let revision: UInt64

    public init(baseURL: URL, revision: UInt64 = 0) {
        self.baseURL = Self.canonical(baseURL)
        self.revision = revision
    }

    private static func canonical(_ url: URL) -> URL {
        guard var components = URLComponents(url: url.standardized, resolvingAgainstBaseURL: false) else {
            return url.standardized
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        components.fragment = nil
        while components.percentEncodedPath.count > 1 && components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath.removeLast()
        }
        return components.url ?? url.standardized
    }
}

/// One current-provider lookup. A known nil is Atlas's cacheable "no such show" answer; `retryableUnknown` means
/// there was no current authority or it did not answer, and must never be confused with an old provider's nil/value.
public enum AiringLookup: Sendable, Equatable {
    case known(SeriesAiring?)
    case retryableUnknown
}

/// The episode model, named apart from `SeriesAiring.Episode` inside that type.
public typealias ListedEpisode = Episode

/// One series to ask den-atlas about: its TMDB id, and its IMDb id as a hint for atlas's TVmaze lookup.
public struct AiringRef: Sendable, Hashable {
    public let tmdb: Int
    public let imdb: String?

    public init(tmdb: TMDBID, imdb: String? = nil) {
        self.tmdb = tmdb.rawValue
        self.imdb = imdb?.isEmpty == false ? imdb : nil
    }
}

extension AddonClient {
    /// den-atlas `GET /airing/tv/{tmdbId}` (`?imdb=` when known): one series' schedule, or nil when TVmaze has no
    /// such show (404). The answer is the same for every household, so it is a plain cacheable GET — every HTTP
    /// cache between here and atlas keeps it for its `max-age` and revalidates it by ETag. `maxAge` is that
    /// `Cache-Control: max-age`, nil when none was sent. A 404 that says atlas's first lookup is still running
    /// (`"pending": true`, `no-store`) throws `AiringError.pending`: the series is asked again later, not taken as
    /// unknown.
    public func airing(_ ref: AiringRef) async throws -> (airing: SeriesAiring?, maxAge: TimeInterval?) {
        var components = URLComponents(url: baseURL.appendingPathComponent("airing/tv/\(ref.tmdb)"),
                                       resolvingAgainstBaseURL: false)
        if let imdb = ref.imdb { components?.queryItems = [URLQueryItem(name: "imdb", value: imdb)] }
        guard let url = components?.url else { throw AddonError.invalidManifest }
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await send(request, maxBytes: 256 * 1024, accepting: [404])
        let cacheControl = response.value(forHTTPHeaderField: "Cache-Control")
        guard response.statusCode != 404 else {
            let pending = (try? JSONDecoder().decode(AiringNotFound.self, from: data))?.pending == true
                || cacheControl?.lowercased().contains("no-store") == true
            if pending { throw AiringError.pending }
            return (nil, Self.maxAge(cacheControl))
        }
        return (try decode(SeriesAiring.self, data), Self.maxAge(cacheControl))
    }

    private struct AiringNotFound: Decodable { let pending: Bool? }

    /// Series one `POST /airing` may name (atlas's limit).
    static let airingBatch = 512

    /// den-atlas `POST /airing`: every series in `refs` (at most `airingBatch`) in one round trip, each with the
    /// `max-age` its GET would carry. A series whose first lookup is still running is left out, so it is asked again
    /// later; a series TVmaze has no show for is there with a nil answer. Not cacheable: a single series' GET is.
    public func airing(_ refs: [AiringRef]) async throws -> [TMDBID: (airing: SeriesAiring?, maxAge: TimeInterval?)] {
        let url = baseURL.appendingPathComponent("airing")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(AiringBatchRequest(series: refs.map {
            AiringBatchRequest.Series(tmdb: $0.tmdb, imdb: $0.imdb)
        }))
        let (data, _) = try await send(request, maxBytes: 4 * 1024 * 1024)
        var answers: [TMDBID: (airing: SeriesAiring?, maxAge: TimeInterval?)] = [:]
        for answer in try decode(AiringBatchAnswer.self, data).airing.compactMap(\.value)
        where answer.pending != true && answer.tmdb > 0 {
            answers[TMDBID(answer.tmdb)] = (answer.airing, answer.maxAge)
        }
        return answers
    }

    private struct AiringBatchRequest: Encodable {
        struct Series: Encodable { let tmdb: Int; let imdb: String? }
        let series: [Series]
    }

    private struct AiringBatchAnswer: Decodable {
        struct Entry: Decodable {
            let tmdb: Int
            let maxAge: TimeInterval?
            let airing: SeriesAiring?
            let pending: Bool?
        }
        /// One malformed entry leaves the rest usable.
        let airing: [SeriesAiring.Lenient<Entry>]
    }

    /// `max-age` from a `Cache-Control` header.
    static func maxAge(_ header: String?) -> TimeInterval? {
        guard let header else { return nil }
        for part in header.split(separator: ",") {
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0].lowercased() == "max-age", let seconds = TimeInterval(pair[1]) {
                return seconds
            }
        }
        return nil
    }
}

/// den-atlas's airing answers. A lone series (a detail page) is its GET through the caller's HTTP client (the cached
/// one, which keeps the answer on disk and revalidates it by ETag); several (Home's sweep of every followed series)
/// are one `POST /airing` per `AddonClient.airingBatch`, where one GET each was hundreds of round trips. Each answer is
/// noted in memory until its `max-age` runs out — hours while a series can still move, days once atlas calls it
/// settled — so a pass asks only for what has gone stale; a series atlas doesn't know is noted as unknown for its
/// max-age too. Where atlas isn't configured or doesn't answer, every caller gets nil and keeps TMDB's dates.
public actor AiringClient {
    private struct Key: Hashable {
        let provider: AiringProvider
        let id: TMDBID
    }

    private struct Entry {
        let lookup: AiringLookup
        let expires: Date
    }

    private enum FetchAnswer: Sendable {
        case success(SeriesAiring?, TimeInterval?)
        case failure(pending: Bool)
    }

    private struct Flight: Sendable {
        let id: UUID
        let task: Task<[TMDBID: FetchAnswer], Never>
    }

    /// atlas is asked over its `airing` transport.
    private let clients: AddonClientFactory
    private let provider: @Sendable () -> AiringProvider?
    private let now: @Sendable () -> Date
    private var activeProvider: AiringProvider?
    /// Distinguishes an A → withdrawn/B → A cycle even if a legacy caller reuses the same provider value.
    private var providerEpoch: UInt64 = 0
    private var entries: [Key: Entry] = [:]
    private var flights: [Key: Flight] = [:]
    /// Used when atlas sends no `max-age`.
    static let defaultMaxAge: TimeInterval = 3600
    /// How long a failed ask is left before asking again, so an atlas that is down isn't asked on every screen.
    static let failureBackoff: TimeInterval = 300

    public init(http: any HTTPClient, base: @escaping @Sendable () -> URL?,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(clients: AddonClientFactory(http: http), provider: { base().map { AiringProvider(baseURL: $0) } },
                  now: now)
    }

    public init(http: any HTTPClient, provider: @escaping @Sendable () -> AiringProvider?,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(clients: AddonClientFactory(http: http), provider: provider, now: now)
    }

    public init(clients: AddonClientFactory, provider: @escaping @Sendable () -> AiringProvider?,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.clients = clients
        self.provider = provider
        self.now = now
    }

    /// Retire entries and cancel shared work as soon as a capability owner announces a provider change. Every read
    /// also synchronizes independently, so a late old request is ignored even if this notification is delayed.
    public func providerDidChange() {
        synchronizeProvider()
    }

    /// One series' answer, nil when atlas has none (or can't be asked).
    public func airing(for series: TMDBID, imdb: String? = nil) async -> SeriesAiring? {
        await airing(for: [AiringRef(tmdb: series, imdb: imdb)])[series]
    }

    /// Current-provider states for all requested ids. Unlike the convenience dictionary below, this preserves the
    /// distinction between Atlas's authoritative nil and a retryable absence of current authority.
    public func lookups(for refs: [AiringRef]) async -> [TMDBID: AiringLookup] {
        synchronizeProvider()
        var unique = Set<Int>()
        let refs = refs.filter { unique.insert($0.tmdb).inserted }
        guard let capturedProvider = activeProvider else {
            return Dictionary(uniqueKeysWithValues: refs.map { (TMDBID($0.tmdb), .retryableUnknown) })
        }
        let capturedEpoch = providerEpoch

        let at = now()
        let stale = refs.filter { ref in
            let key = Key(provider: capturedProvider, id: TMDBID(ref.tmdb))
            return entries[key].map { $0.expires <= at } ?? true
        }
        let unclaimed = stale.filter {
            flights[Key(provider: capturedProvider, id: TMDBID($0.tmdb))] == nil
        }
        if !unclaimed.isEmpty {
            let id = UUID()
            let client = clients.airing(base: capturedProvider.baseURL)
            let task = Task.detached {
                await Self.fetch(unclaimed, client: client)
            }
            let flight = Flight(id: id, task: task)
            for ref in unclaimed {
                flights[Key(provider: capturedProvider, id: TMDBID(ref.tmdb))] = flight
            }
        }

        var awaited = Set<UUID>()
        for ref in stale {
            let key = Key(provider: capturedProvider, id: TMDBID(ref.tmdb))
            guard let flight = flights[key], awaited.insert(flight.id).inserted else { continue }
            let answers = await flight.task.value
            synchronizeProvider()
            retireFlight(flight.id)
            guard activeProvider == capturedProvider, providerEpoch == capturedEpoch else { continue }
            keep(answers, provider: capturedProvider, at: at)
        }

        synchronizeProvider()
        guard activeProvider == capturedProvider, providerEpoch == capturedEpoch else {
            return Dictionary(uniqueKeysWithValues: refs.map { (TMDBID($0.tmdb), .retryableUnknown) })
        }
        return Dictionary(uniqueKeysWithValues: refs.map { ref in
            let id = TMDBID(ref.tmdb)
            return (id, entries[Key(provider: capturedProvider, id: id)]?.lookup ?? .retryableUnknown)
        })
    }

    /// The answers atlas has for `refs`: what is still fresh comes from memory, the rest is asked — one GET for a
    /// lone series, else one `POST /airing` per batch.
    public func airing(for refs: [AiringRef]) async -> [TMDBID: SeriesAiring] {
        let lookups = await lookups(for: refs)
        var answers: [TMDBID: SeriesAiring] = [:]
        for (id, lookup) in lookups {
            if case .known(let airing?) = lookup { answers[id] = airing }
        }
        return answers
    }

    private nonisolated static func fetch(_ refs: [AiringRef], client: AddonClient) async -> [TMDBID: FetchAnswer] {
        if let only = refs.first, refs.count == 1 {
            do {
                let answer = try await client.airing(only)
                return [TMDBID(only.tmdb): .success(answer.airing, answer.maxAge)]
            } catch {
                return [TMDBID(only.tmdb): .failure(pending: error as? AiringError == .pending)]
            }
        }
        let batches = stride(from: 0, to: refs.count, by: AddonClient.airingBatch).map {
            Array(refs[$0..<min($0 + AddonClient.airingBatch, refs.count)])
        }
        let answers = await orderedConcurrentMap(batches) { batch in
            do {
                let found = try await client.airing(batch)
                return batch.map { ref in
                    (TMDBID(ref.tmdb), found[TMDBID(ref.tmdb)].map {
                        FetchAnswer.success($0.airing, $0.maxAge)
                    } ?? .failure(pending: true))
                }
            } catch {
                return batch.map { (TMDBID($0.tmdb), .failure(pending: error as? AiringError == .pending)) }
            }
        }
        return Dictionary(answers.flatMap { $0 }, uniquingKeysWith: { _, newer in newer })
    }

    /// Note one wave's answers: each for its max-age; a failure keeps what atlas said last for the short backoff.
    private func keep(_ answers: [TMDBID: FetchAnswer], provider: AiringProvider, at: Date) {
        var failures = 0
        for (id, result) in answers {
            let key = Key(provider: provider, id: id)
            switch result {
            case .success(let airing, let maxAge):
                entries[key] = Entry(lookup: .known(airing),
                                     expires: at.addingTimeInterval(maxAge ?? Self.defaultMaxAge))
            case .failure(let pending):
                if !pending { failures += 1 }
                entries[key] = Entry(lookup: entries[key]?.lookup ?? .retryableUnknown,
                                     expires: at.addingTimeInterval(Self.failureBackoff))
            }
        }
        if failures > 0 {
            DenLog.shared.warning(.addon, "airing: atlas didn't answer for \(failures) series, keeping TMDB's dates")
        }
    }

    private func synchronizeProvider() {
        let current = provider()
        guard current != activeProvider else { return }
        activeProvider = current
        providerEpoch &+= 1
        entries.removeAll(keepingCapacity: true)
        var cancelled = Set<UUID>()
        for flight in flights.values where cancelled.insert(flight.id).inserted { flight.task.cancel() }
        flights.removeAll(keepingCapacity: true)
    }

    private func retireFlight(_ id: UUID) {
        flights = flights.filter { $0.value.id != id }
    }

    /// `episodes` with atlas's dates applied, or as TMDB gave them when atlas has nothing for the series.
    public func applying(to episodes: [Episode], series: TMDBID) async -> [Episode] {
        guard let airing = await airing(for: series) else { return episodes }
        return airing.applied(to: episodes)
    }
}
