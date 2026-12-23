import Foundation
import Synchronization
import Testing
@testable import DenKit

/// den-atlas's two airing routes over recorded answers: `GET /airing/tv/<id>` (a 404 for a series it has no answer
/// for) and `POST /airing`, each with `maxAge(tmdb, known)` seconds of freshness and `latency` before it answers, as a
/// round trip to a remote atlas takes. `pending` series answer as a first lookup still running.
final class FakeAtlas: HTTPClient, @unchecked Sendable {
    private let answers: [Int: Data]
    private let maxAge: @Sendable (Int, Bool) -> Int
    private let latency: Duration
    private let pending: Set<Int>
    private let state = Mutex<[URLRequest]>([])

    init(answers: [Int: Data], maxAge: @escaping @Sendable (Int, Bool) -> Int = { _, _ in 21600 },
         latency: Duration = .zero, pending: Set<Int> = []) {
        self.answers = answers; self.maxAge = maxAge; self.latency = latency; self.pending = pending
    }

    var requests: [URLRequest] { state.withLock { $0 } }
    var requestCount: Int { requests.count }
    var requestedURLs: [String] { requests.compactMap { $0.url?.absoluteString } }
    var lastRequest: URLRequest? { requests.last }
    /// How many series each `POST /airing` named.
    var batches: [Int] {
        requests.filter { $0.httpMethod == "POST" }.map { request in
            ((try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: [Any]])?["series"]?
                .count ?? 0
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        state.withLock { $0.append(request) }
        if latency > .zero { try await Task.sleep(for: latency) }
        guard let url = request.url else { throw URLError(.badURL) }
        func respond(_ status: Int, _ body: Data, _ headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
            (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"].merging(headers) { $1 })!)
        }
        if request.httpMethod == "POST", url.path.hasSuffix("/airing") {
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let series = (body?["series"] as? [[String: Any]] ?? []).compactMap { $0["tmdb"] as? Int }
            let entries = series.map { tmdb -> String in
                if pending.contains(tmdb) { return #"{"tmdb":\#(tmdb),"pending":true}"# }
                let known = answers[tmdb]
                let airing = known.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
                return #"{"tmdb":\#(tmdb),"maxAge":\#(maxAge(tmdb, known != nil)),"airing":\#(airing)}"#
            }
            return respond(200, Data(#"{"airing":[\#(entries.joined(separator: ","))]}"#.utf8),
                           ["Cache-Control": "no-store"])
        }
        guard let tmdb = Int(url.lastPathComponent), url.path.contains("/airing/tv/") else {
            return respond(404, Data())
        }
        if pending.contains(tmdb) {
            return respond(404, Data(#"{"error":"not_found","pending":true}"#.utf8), ["Cache-Control": "no-store"])
        }
        let cache = ["Cache-Control": "public, max-age=\(maxAge(tmdb, answers[tmdb] != nil))"]
        return answers[tmdb].map { respond(200, $0, cache) } ?? respond(404, Data(#"{"error":"not_found"}"#.utf8), cache)
    }
}

/// den-atlas `POST /airing`, against the recorded Dexter: Resurrection answer: TVmaze dates S2E1 on
/// Paramount+ on Friday 2026-10-30, where TMDB dates it by the broadcast slot, Sunday 2026-11-01.
@Suite("Airing")
struct AiringTests {
    private let base = URL(string: "https://atlas.example/cfg")!
    private let dexter = TMDBID(259909)
    private let helsinki = TimeZone(identifier: "Europe/Helsinki")!

    private func day(_ string: String) -> Date { TMDBDate.parse(string)! }
    private func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    /// atlas with the two recorded answers; any other series is unknown.
    private func atlas(maxAge: Int = 3600) throws -> FakeAtlas {
        FakeAtlas(answers: [259909: try Fixtures.data("atlas/airing-dexter.json"),
                            1399: try Fixtures.data("atlas/airing-ended.json")],
                  maxAge: { _, _ in maxAge })
    }

    /// Both recorded answers, as the rows and the due rule read them.
    private func recorded() async throws -> [TMDBID: SeriesAiring] {
        await AiringClient(http: try atlas(), base: { [base] in base })
            .airing(for: [AiringRef(tmdb: dexter), AiringRef(tmdb: TMDBID(1399))])
    }

    /// TMDB's season 2 as it stands: S2E1 on the Sunday slot.
    private var tmdbSeason: [Episode] {
        [Episode(id: TMDBID(1), episodeNumber: 1, seasonNumber: 2, name: "Risky Business", overview: "",
                 stillPath: nil, airDate: day("2026-11-01"), runtime: nil, voteAverage: 0),
         Episode(id: TMDBID(2), episodeNumber: 2, seasonNumber: 2, name: "Young Blood", overview: "",
                 stillPath: nil, airDate: day("2026-11-08"), runtime: nil, voteAverage: 0),
         Episode(id: TMDBID(9), episodeNumber: 9, seasonNumber: 2, name: "Later", overview: "",
                 stillPath: nil, airDate: day("2026-12-27"), runtime: nil, voteAverage: 0)]
    }

    final class Clock: Sendable {
        private let value: Mutex<Date>
        init(_ date: Date) { value = Mutex(date) }
        var now: Date { value.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    // MARK: - Wire

    @Test("GETs one series with its IMDb hint and decodes the recorded answer; an unknown series is nil")
    func test_wire() async throws {
        let mock = try atlas()
        let addon = AddonClient(httpClient: mock, baseURL: base)
        let (got, maxAge) = try await addon.airing(AiringRef(tmdb: dexter, imdb: "tt33043892"))
        let sent = try #require(mock.lastRequest)
        #expect(sent.httpMethod == "GET" && sent.httpBody == nil)
        #expect(sent.url?.absoluteString == "https://atlas.example/cfg/airing/tv/259909?imdb=tt33043892")
        #expect(maxAge == 3600)
        _ = try await addon.airing(AiringRef(tmdb: TMDBID(1399)))
        #expect(mock.lastRequest?.url?.absoluteString == "https://atlas.example/cfg/airing/tv/1399")
        #expect(try await addon.airing(AiringRef(tmdb: TMDBID(5))).airing == nil)

        let series = try await recorded()
        let answer = try #require(got)
        #expect(series[dexter] == answer)
        #expect(answer.status == .running && answer.standing == .returning)
        #expect(answer.service == "Paramount+")
        #expect(answer.previous?.date == day("2026-10-30") && answer.previous?.name == "Risky Business")
        #expect(answer.next?.coord == EpisodeCoord(season: 2, episode: 2))
        #expect(answer.upcoming.count == 2)
        #expect(answer.seasonPremiere?.date == day("2026-10-30"))
        let ended = try #require(series[TMDBID(1399)])
        #expect(ended.standing == .ended && ended.service == nil && ended.next == nil && ended.seasonPremiere == nil)
        #expect(ended.previous?.name == nil)
        #expect(ended.previous?.time == "21:00" && ended.previous?.zone == "America/New_York")
    }

    // MARK: - One date

    @Test("Dexter S2E1 is out on Friday the 30th, as TVmaze says, not on TMDB's Sunday")
    func test_dexterOutOnFriday() async throws {
        let client = AiringClient(http: try atlas(), base: { [base] in base })
        let season = await client.applying(to: tmdbSeason, series: dexter)
        let premiere = season[0]
        #expect(premiere.airDate == day("2026-10-30"))
        #expect(premiere.release?.service == "Paramount+")
        // Friday morning in Helsinki: out, so it resolves and the list says nothing of a date.
        #expect(premiere.airWindow(now: at("2026-10-30T07:00:00Z"), timeZone: helsinki) == .aired)
        #expect(premiere.releaseNotice(now: at("2026-10-30T07:00:00Z"), timeZone: helsinki) == nil)
        // The day before: "Out Fri 30 Oct on Paramount+".
        #expect(premiere.releaseNotice(now: at("2026-10-29T07:00:00Z"), timeZone: helsinki)
            == .out(day("2026-10-30"), service: "Paramount+"))
        // TMDB alone kept it waiting for Sunday.
        #expect(tmdbSeason[0].airWindow(now: at("2026-10-30T07:00:00Z"), timeZone: helsinki) == .near(day("2026-11-01")))
        #expect(tmdbSeason[0].releaseNotice(now: at("2026-10-30T07:00:00Z"), timeZone: helsinki)
            == .airs(day("2026-11-01")))
        // E2 takes atlas's Friday too; E9, which atlas doesn't name, keeps TMDB's date.
        #expect(season[1].airDate == day("2026-11-06") && season[1].release != nil)
        #expect(season[2] == tmdbSeason[2])
    }

    @Test("the episode list keeps the episode not out yet, which is the one that says when it comes out")
    func test_listingKeepsUpcoming() async throws {
        let client = AiringClient(http: try atlas(), base: { [base] in base })
        let season = await client.applying(to: tmdbSeason, series: dexter)
        let now = at("2026-10-31T10:00:00Z")
        // The library knows S2E1 only: aired episodes are all its season layout lists.
        let rows = EpisodeListing.coords(season: 2, known: [EpisodeCoord(season: 2, episode: 1),
                                                            EpisodeCoord(season: 1, episode: 4)],
                                         listed: season, now: now, timeZone: helsinki)
        #expect(rows == [EpisodeCoord(season: 2, episode: 1), EpisodeCoord(season: 2, episode: 2),
                         EpisodeCoord(season: 2, episode: 9)])
        let next = try #require(season.first { $0.episodeNumber == 2 })
        #expect(next.releaseNotice(now: now, timeZone: helsinki)?.text(locale: Locale(identifier: "en_GB"))
            == "Out Fri 6 Nov on Paramount+")
        // An aired episode the library doesn't know is not added from the listing.
        #expect(EpisodeListing.coords(season: 2, known: [], listed: season, now: at("2026-11-07T10:00:00Z"),
                                      timeZone: helsinki) == [EpisodeCoord(season: 2, episode: 9)])
    }

    @Test("the release day reads in UTC, so it is Friday everywhere")
    func test_releaseDayText() {
        let english = Locale(identifier: "en_GB")
        #expect(ReleaseNotice.day(day("2026-11-06"), locale: english) == "Fri 6 Nov")
        #expect(ReleaseNotice.out(day("2026-11-06"), service: "Paramount+").text(locale: english)
            == "Out Fri 6 Nov on Paramount+")
        #expect(ReleaseNotice.out(day("2026-11-06"), service: nil).text(locale: english) == "Out Fri 6 Nov")
        #expect(ReleaseNotice.airs(day("2026-11-01")).text(locale: english).hasPrefix("Airs "))
    }

    @Test("with atlas down, unconfigured, or silent on a series, TMDB's dates stand")
    func test_fallbackToTMDB() async throws {
        let tmdb = tmdbSeason
        let atlasBase = base
        let down = AiringClient(http: MockHTTPClient().on("/airing", .status(503)), base: { atlasBase })
        let downSeason = await down.applying(to: tmdb, series: dexter)
        #expect(downSeason == tmdb)
        let mock = try atlas()
        let unconfiguredSeason = await AiringClient(http: mock, base: { nil }).applying(to: tmdb, series: dexter)
        #expect(unconfiguredSeason == tmdb)
        #expect(mock.requestCount == 0)
        let unknown = AiringClient(http: MockHTTPClient().setFallback(.status(404)), base: { atlasBase })
        let unknownSeason = await unknown.applying(to: tmdb, series: dexter)
        #expect(unknownSeason == tmdb)
    }

    @Test("answers are kept for atlas's max-age, unknown series included, then asked again")
    func test_cache() async throws {
        let mock = try atlas(maxAge: 600)
        let clock = Clock(at("2026-10-30T07:00:00Z"))
        let client = AiringClient(http: mock, base: { [base] in base }, now: { clock.now })
        let refs = [AiringRef(tmdb: dexter), AiringRef(tmdb: TMDBID(42))]
        #expect(await client.airing(for: refs).keys.sorted { $0.rawValue < $1.rawValue } == [dexter])
        _ = await client.airing(for: refs)
        _ = await client.airing(for: dexter)
        #expect(mock.requestCount == 1, "both in one POST, then memory")
        #expect(mock.batches == [2])
        clock.advance(601)
        _ = await client.airing(for: refs)
        #expect(mock.requestCount == 2, "both expired: asked again together")
        #expect(mock.batches == [2, 2])
    }

    @Test("a settled series is kept for the days atlas says, while a running one is asked again in hours")
    func test_settledKeptForDays() async throws {
        let clock = Clock(at("2026-10-30T07:00:00Z"))
        let mock = FakeAtlas(answers: [259909: try Fixtures.data("atlas/airing-dexter.json"),
                                       1399: try Fixtures.data("atlas/airing-ended.json")],
                             maxAge: { tmdb, _ in tmdb == 259909 ? 21600 : 5 * 86400 })
        let client = AiringClient(http: mock, base: { [base] in base }, now: { clock.now })
        let refs = [AiringRef(tmdb: dexter), AiringRef(tmdb: TMDBID(1399)), AiringRef(tmdb: TMDBID(7))]
        _ = await client.airing(for: refs)
        clock.advance(7 * 3600)
        #expect(await client.airing(for: refs).count == 2)
        #expect(mock.requestedURLs.last == "https://atlas.example/cfg/airing/tv/259909",
                "only the running series is stale: its own cacheable GET")
        clock.advance(5 * 86400)
        _ = await client.airing(for: refs)
        #expect(mock.batches == [3, 3], "five days on, the settled ones are asked again")
    }

    @Test("a sweep is one POST per 512 series; a pending lookup is asked again after the backoff")
    func test_batches() async throws {
        let clock = Clock(at("2026-10-30T07:00:00Z"))
        let mock = FakeAtlas(answers: [259909: try Fixtures.data("atlas/airing-dexter.json")], pending: [600])
        let client = AiringClient(http: mock, base: { [base] in base }, now: { clock.now })
        let refs = (1...700).map { AiringRef(tmdb: TMDBID($0)) } + [AiringRef(tmdb: dexter), AiringRef(tmdb: TMDBID(3))]
        let answers = await client.airing(for: refs)
        #expect(answers.keys.map(\.rawValue) == [259909])
        #expect(mock.batches.sorted() == [189, 512], "701 distinct series, in two requests")
        let sent = try #require(mock.requests.first { $0.httpMethod == "POST" })
        #expect(sent.url?.absoluteString == "https://atlas.example/cfg/airing")
        #expect(sent.value(forHTTPHeaderField: "Content-Type") == "application/json")
        _ = await client.airing(for: refs)
        #expect(mock.requestCount == 2, "the pending one waits out the backoff")
        clock.advance(AiringClient.failureBackoff + 1)
        _ = await client.airing(for: refs)
        #expect(mock.requestedURLs.last == "https://atlas.example/cfg/airing/tv/600")
    }

    @Test("a failed batch keeps TMDB's dates and waits out the backoff for every series in it")
    func test_batchFailure() async {
        let clock = Clock(at("2026-10-30T07:00:00Z"))
        let atlasBase = base
        let down = MockHTTPClient().on("/airing", .status(503))
        let client = AiringClient(http: down, base: { atlasBase }, now: { clock.now })
        let refs = (1...3).map { AiringRef(tmdb: TMDBID($0)) }
        #expect(await client.airing(for: refs).isEmpty)
        _ = await client.airing(for: refs)
        #expect(down.requestCount == 1)
        clock.advance(AiringClient.failureBackoff + 1)
        _ = await client.airing(for: refs)
        #expect(down.requestCount == 2)
    }

    @Test("an unknown series is kept unknown for the 404's max-age; a pending lookup is asked again soon")
    func test_notFoundAndPending() async throws {
        let clock = Clock(at("2026-10-30T07:00:00Z"))
        let atlasBase = base
        let unknown = MockHTTPClient().setFallback(
            .status(404, body: Data(#"{"error":"not_found"}"#.utf8)).with(headers: ["Cache-Control": "public, max-age=21600"]))
        let quiet = AiringClient(http: unknown, base: { atlasBase }, now: { clock.now })
        #expect(await quiet.airing(for: TMDBID(5)) == nil)
        clock.advance(3 * 3600)
        _ = await quiet.airing(for: TMDBID(5))
        #expect(unknown.requestCount == 1, "six hours, as the 404 said")

        let pending = MockHTTPClient().setFallback(
            .status(404, body: Data(#"{"error":"not_found","pending":true}"#.utf8)).with(headers: ["Cache-Control": "no-store"]))
        do {
            _ = try await AddonClient(httpClient: pending, baseURL: base).airing(AiringRef(tmdb: TMDBID(5)))
            Issue.record("a pending lookup is not an answer")
        } catch {
            #expect(error as? AiringError == .pending)
        }
        let waiting = AiringClient(http: pending, base: { atlasBase }, now: { clock.now })
        _ = await waiting.airing(for: TMDBID(5))
        clock.advance(AiringClient.failureBackoff + 1)
        _ = await waiting.airing(for: TMDBID(5))
        #expect(pending.requestCount == 3, "asked again after the short backoff, not kept as unknown for hours")
    }

    @Test("every followed series is asked once, all in one request")
    func test_onePerSeries() async throws {
        let mock = try atlas()
        let client = AiringClient(http: mock, base: { [base] in base })
        _ = await client.airing(for: (1...20).map { AiringRef(tmdb: TMDBID($0)) } + [AiringRef(tmdb: TMDBID(3))])
        #expect(mock.batches == [20])
    }

    // MARK: - New episode

    /// den-core's new episode for `series` on Continue Watching at `entry`, by atlas's recorded answer, on `now`'s day.
    private func released(_ series: TMDBID, entry: EpisodeCoord, now: Date) async throws -> [EpisodeCoord] {
        let answers = try await recorded()
        let candidate = FollowedSeries(id: series, title: "", standing: .onRow(entry, upcoming: false))
        let decision = NewEpisodePolicy.decide([candidate], entries: [series: entry], airing: answers, now: now,
                                               timeZone: helsinki)
        return (decision?.new ?? []).map(\.released)
    }

    @Test("the released episode is the latest one out, within a week")
    func test_due() async throws {
        #expect(try await released(dexter, entry: EpisodeCoord(season: 2, episode: 1), now: at("2026-10-31T10:00:00Z"))
            == [EpisodeCoord(season: 2, episode: 1)])
        #expect(try await released(dexter, entry: EpisodeCoord(season: 2, episode: 2), now: at("2026-11-06T10:00:00Z"))
            == [EpisodeCoord(season: 2, episode: 2)], "next, once its date comes, before atlas moves it to previous")
        #expect(try await released(dexter, entry: EpisodeCoord(season: 2, episode: 1),
                                   now: at("2026-10-29T10:00:00Z")).isEmpty)
        #expect(try await released(TMDBID(1399), entry: EpisodeCoord(season: 8, episode: 6),
                                   now: at("2026-10-31T10:00:00Z")).isEmpty,
                "an ended show's last episode is not news")
    }

    /// Season 1 finished: Continue Watching offers S2E1, by atlas's recorded answer on `now`'s day.
    private func caughtUp(_ now: Date, progress: NewEpisodePolicy.Progress? = nil) async throws
        -> [NewEpisodePolicy.New] {
        let entry = EpisodeCoord(season: 2, episode: 1)
        let candidate = FollowedSeries(id: dexter, title: "Dexter: Resurrection", standing: .onRow(entry, upcoming: false))
        return NewEpisodePolicy.decide([candidate], entries: [dexter: entry], airing: try await recorded(),
                                       progress: progress.map { [dexter: $0] } ?? [:], now: now,
                                       timeZone: helsinki)?.new ?? []
    }

    private final class Calls: Sendable {
        private let value = Mutex<[String]>([])
        func record(_ call: String) { value.withLock { $0.append(call) } }
        var all: [String] { value.withLock { $0 } }
    }

    private func monitor(_ clock: Clock, suite: String) -> NewEpisodeMonitor {
        NewEpisodeMonitor(suiteName: suite, scope: "owner", now: { clock.now })
    }

    private func freshSuite() -> String {
        let name = "den.tests.newEpisodes.\(UUID().uuidString)"
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        return name
    }

    @Test("a due episode is searched at most every 30 minutes until sources are found, then it is new")
    func test_recheckThrottleAndFound() async throws {
        let clock = Clock(at("2026-10-30T07:00:00Z"))
        let suite = freshSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let monitor = monitor(clock, suite: suite)
        let searches = Calls()
        let sources = Calls()
        let search: @Sendable (TMDBID, EpisodeCoord) async -> Bool = { series, coord in
            searches.record("\(series.rawValue) S\(coord.season)E\(coord.episode)")
            return !sources.all.isEmpty
        }

        let first = try await caughtUp(clock.now)
        #expect(await monitor.check(first, search: search).isEmpty)
        #expect(searches.all == ["259909 S2E1"])
        clock.advance(10 * 60)
        _ = await monitor.check(try await caughtUp(clock.now), search: search)
        #expect(searches.all.count == 1, "ten minutes later is too soon to search again")
        clock.advance(21 * 60)
        sources.record("found")
        let found = await monitor.check(try await caughtUp(clock.now), search: search)
        #expect(searches.all.count == 2)
        #expect(found.map(\.code) == ["S2E1"])
        #expect(found.first?.service == "Paramount+" && found.first?.title == "Dexter: Resurrection")
        clock.advance(60 * 60)
        let later = try await caughtUp(clock.now)
        #expect(await monitor.check(later, search: search).isEmpty)
        #expect(searches.all.count == 2, "found is found: no more searches")

        // Kept: a background refresh's find is there for the app.
        let reopened = self.monitor(clock, suite: suite)
        #expect(await reopened.current().map(\.code) == ["S2E1"])
    }

    @Test("a refused fresh rebuild never advances the thirty-minute recheck throttle")
    func test_limitedRefreshDoesNotThrottleRecovery() async throws {
        let clock = Clock(at("2026-10-30T07:00:00Z"))
        let suite = freshSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let monitor = monitor(clock, suite: suite)
        let news = try await caughtUp(clock.now)
        let searches = Calls()
        let answers = Mutex<[NewEpisodeSearchResult]>([.retry, .found])
        let search: @Sendable (TMDBID, EpisodeCoord) async -> NewEpisodeSearchResult = { _, _ in
            searches.record("asked")
            return answers.withLock { $0.removeFirst() }
        }

        #expect(await monitor.check(news, search: search).isEmpty)
        let found = await monitor.check(news, search: search)

        #expect(searches.all.count == 2, "the admitted retry is allowed immediately at the same clock instant")
        #expect(found.map(\.code) == ["S2E1"])
    }

    @Test("new clears once the episode is started, or the series is no longer followed")
    func test_cleared() async throws {
        let clock = Clock(at("2026-10-31T07:00:00Z"))
        let (suite, otherSuite) = (freshSuite(), freshSuite())
        defer { for name in [suite, otherSuite] { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) } }
        let monitor = monitor(clock, suite: suite)
        _ = await monitor.check(try await caughtUp(clock.now), search: { _, _ in true })
        #expect(await monitor.current().count == 1)
        let started = NewEpisodePolicy.Progress(fraction: 0.3, watched: false)
        _ = await monitor.check(try await caughtUp(clock.now, progress: started), search: { _, _ in true })
        #expect(await monitor.current().isEmpty)

        let other = self.monitor(clock, suite: otherSuite)
        _ = await other.check(try await caughtUp(clock.now), search: { _, _ in true })
        _ = await other.check([], search: { _, _ in true })
        #expect(await other.current().isEmpty)
    }

    @Test("an episode already started is never searched or marked")
    func test_startedNeverSearched() async throws {
        let clock = Clock(at("2026-10-31T07:00:00Z"))
        let suite = freshSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let monitor = monitor(clock, suite: suite)
        let searches = Calls()
        let started = NewEpisodePolicy.Progress(fraction: 0, watched: true)
        _ = await monitor.check(try await caughtUp(clock.now, progress: started),
                                search: { _, _ in searches.record("x"); return true })
        #expect(searches.all.isEmpty)
        #expect(await monitor.current().isEmpty)
    }

    // MARK: - Rows

    @Test("Coming up reads atlas's premiere and episodes: the soonest within 30 days, today included")
    func test_rows() async throws {
        let series = try await recorded()
        // Ten days before the premiere it is coming up as one, Season 2.
        let before = NewEpisodePolicy.comingUp(series, now: at("2026-10-20T10:00:00Z"), timeZone: helsinki)
        #expect(before.map(\.series) == [dexter])
        #expect(before.first?.coord == EpisodeCoord(season: 2, episode: 1) && before.first?.isPremiere == true)
        // Its day: still coming up, today included.
        let premiere = NewEpisodePolicy.comingUp(series, now: at("2026-10-30T10:00:00Z"), timeZone: helsinki)
        #expect(premiere.first?.coord == EpisodeCoord(season: 2, episode: 1))
        // The day after, S2E2 next Friday, an episode.
        let week = NewEpisodePolicy.comingUp(series, now: at("2026-11-01T10:00:00Z"), timeZone: helsinki)
        #expect(week.map(\.series) == [dexter])
        #expect(week.first?.coord == EpisodeCoord(season: 2, episode: 2) && week.first?.isPremiere == false)
        #expect(NewEpisodePolicy.comingUp(series, now: at("2026-11-20T10:00:00Z"), timeZone: helsinki).isEmpty)
    }
}

/// A household of 794 followed series in the split measured on den's live atlas (2026-11-03): 511 ended with nothing
/// dated ahead, 161 TVmaze has no show for, 110 running or undecided with nothing ahead, 12 dated. Each request takes
/// `DEN_AIRING_LATENCY_MS` (50 ms), as a round trip to atlas over a slow network does. A first sweep, then a relaunch
/// seven hours later: memory empty, the app's persistent HTTP cache keeping what each max-age allows.
/// `DEN_AIRING_SETTLED=0` answers every series with six hours, as atlas did before it marked settled ones.
@Suite("Airing benchmark")
struct AiringBenchmarkTests {
    private struct Sweep {
        let requests: Int
        let seconds: Double
        let answers: Int
    }

    @Test("benchmark: a big household's sweep under 50 ms of latency per request")
    func benchmark_householdSweep() async throws {
        // The first 161 unknown, the next 511 ended, the rest (122) can still move.
        let (unknown, ended) = (161, 511)
        let ids = (1...794).map { 100_000 + $0 }
        var answers: [Int: Data] = [:]
        let endedAnswer = try Fixtures.data("atlas/airing-ended.json")
        let running = try Fixtures.data("atlas/airing-dexter.json")
        for (index, id) in ids.enumerated() where index >= unknown {
            answers[id] = index < unknown + ended ? endedAnswer : running
        }
        let longFresh = ProcessInfo.processInfo.environment["DEN_AIRING_SETTLED"] != "0"
        let maxAge: @Sendable (Int, Bool) -> Int = { [answers] tmdb, known in
            // atlas's `tvmaze::max_age`: settled for 5 days plus up to 96 hours by id, else six hours.
            longFresh && (!known || answers[tmdb] == endedAnswer) ? 5 * 86400 + (tmdb % 96) * 3600 : 21600
        }
        let milliseconds = Int(ProcessInfo.processInfo.environment["DEN_AIRING_LATENCY_MS"] ?? "") ?? 50
        let latency = Duration.milliseconds(milliseconds)
        let refs = ids.map { AiringRef(tmdb: TMDBID($0)) }
        let base = URL(string: "https://atlas.example/cfg")!
        let time = TestTimeSource(ISO8601DateFormatter().date(from: "2026-11-03T07:00:00Z")!)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("den-airing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DiskCacheStore(directory: directory, time: time)
        func sweep() async -> Sweep {
            let atlas = FakeAtlas(answers: answers, maxAge: maxAge, latency: latency)
            // The app's own airing client: the persistent HTTP cache, as `AppModel` builds it.
            let http = CachingHTTPClient(wrapping: atlas, store: store, ttl: 3600)
            let client = AiringClient(http: http, base: { base }, now: { time.now })
            let started = ContinuousClock.now
            let found = await client.airing(for: refs)
            let took = ContinuousClock.now - started
            return Sweep(requests: atlas.requestCount,
                         seconds: Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18,
                         answers: found.count)
        }
        let first = await sweep()
        time.advance(by: 7 * 3600)
        let relaunch = await sweep()
        print("airing-benchmark latency=\(latency) first: \(first.requests) requests \(first.seconds)s " +
              "\(first.answers) answers · relaunch +7h: \(relaunch.requests) requests \(relaunch.seconds)s")
        #expect(first.answers == ids.count - unknown)
        #expect(first.requests <= 2 && relaunch.requests <= 2)
    }
}
