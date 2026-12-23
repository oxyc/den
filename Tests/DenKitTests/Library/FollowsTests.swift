import Foundation
import Testing
@testable import DenKit

/// den-spec follows-v1: the rows, the event identity and the derivation, against the spec's own vectors.
@Suite("Follows")
struct FollowsTests {
    private typealias Values = [String: WireStamped<ConfigValue?>]

    private static func vectors() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "spec/vectors/follows-v1.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func values(_ json: Any?) throws -> Values {
        guard let json else { return [:] }
        return try JSONDecoder().decode(Values.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private static func dated(_ json: Any?) -> UpdateFacts.Dated? {
        guard let one = json as? [String: Any], let season = one["season"] as? Int,
              let episode = one["episode"] as? Int, let date = one["date"] as? String else { return nil }
        return UpdateFacts.Dated(season: season, episode: episode, date: date)
    }

    /// Atlas's answer as the reconcile hands it to den-core: only whole-day dates parse, as from `/airing`.
    private static func seriesAiring(_ value: [String: Any]) -> SeriesAiring {
        func episode(_ json: Any?) -> SeriesAiring.Episode? {
            guard let one = json as? [String: Any], let season = one["season"] as? Int,
                  let episode = one["episode"] as? Int,
                  let date = (one["date"] as? String).flatMap(TMDBDate.parse) else { return nil }
            return SeriesAiring.Episode(season: season, episode: episode, date: date)
        }
        let premiere = (value["seasonPremiere"] as? [String: Any]).flatMap { one -> SeriesAiring.Premiere? in
            guard let season = one["season"] as? Int,
                  let date = (one["date"] as? String).flatMap(TMDBDate.parse) else { return nil }
            return SeriesAiring.Premiere(season: season, date: date)
        }
        return SeriesAiring(source: value["source"] as? String ?? "tmdb", status: .running, service: nil,
                            next: episode(value["next"]), previous: episode(value["previous"]),
                            upcoming: (value["upcoming"] as? [Any] ?? []).compactMap(episode), seasonPremiere: premiere)
    }

    /// §3.1's episode window is den-core's `new_episodes` answer, asked as the reconcile asks it.
    private static func facts(_ json: [String: Any], today: String) -> UpdateFacts {
        var facts = UpdateFacts()
        var answers: [TMDBID: SeriesAiring] = [:]
        for (id, value) in json["airing"] as? [String: [String: Any]] ?? [:] {
            answers[TMDBID(Int(id)!)] = seriesAiring(value)
            let listed = [value["previous"], value["next"]] + (value["upcoming"] as? [Any] ?? [])
            let premiere = (value["seasonPremiere"] as? [String: Any]).flatMap { one -> (Int, String)? in
                guard let season = one["season"] as? Int, let date = one["date"] as? String else { return nil }
                return (season, date)
            }
            facts.airing[Int(id)!] = UpdateFacts.Airing(
                source: value["source"] as? String ?? "tmdb",
                observedAt: (value["observedAt"] as? NSNumber)?.int64Value ?? 0,
                episodes: listed.compactMap(dated), premiere: premiere.map { (season: $0.0, date: $0.1) })
        }
        facts.released = UpdatesReconcile.released(answers, today: today)
        for (id, value) in json["films"] as? [String: [String: Any]] ?? [:] {
            facts.films[Int(id)!] = UpdateFacts.Release(
                date: value["date"] as? String, observedAt: (value["observedAt"] as? NSNumber)?.int64Value ?? 0)
        }
        for (id, value) in json["credits"] as? [String: [String: Any]] ?? [:] {
            let titles = (value["titles"] as? [[String: Any]] ?? []).compactMap { title -> (WireTitle, String?)? in
                guard let type = (title["type"] as? String).flatMap(MediaType.init(rawValue:)),
                      let id = title["id"] as? Int else { return nil }
                return (WireTitle(type: type, id: id), title["date"] as? String)
            }
            facts.credits[Int(id)!] = UpdateFacts.Credits(
                observedAt: (value["observedAt"] as? NSNumber)?.int64Value ?? 0, titles: titles)
        }
        return facts
    }

    private static func json(_ list: UpdatesList) -> [String: Any] {
        let events = list.events.map { event -> [String: Any] in
            var json: [String: Any] = [
                "id": event.id, "type": event.type.rawValue,
                "title": ["type": event.title.type.rawValue, "id": event.title.id],
                "date": event.date, "precision": "day", "source": event.source, "observedAt": event.observedAt,
                "via": event.via, "read": event.read,
            ]
            if let season = event.season { json["season"] = season }
            if let episode = event.episode { json["episode"] = episode }
            return json
        }
        return ["events": events, "unread": list.unread]
    }

    private static func canonical(_ json: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    @Test("follow rows read as den-spec says")
    func followCases() throws {
        for vector in try #require(Self.vectors()["followCases"] as? [[String: Any]]) {
            let values = try Self.values(vector["values"]).mapValues(\.value)
            let active = Follows.active(values).mapValues { NSNumber(value: $0) }
            #expect(try Self.canonical(active) == Self.canonical(vector["active"]!), "\(vector["name"]!)")
        }
    }

    @Test("update marks and their retention read as den-spec says")
    func updateCases() throws {
        for vector in try #require(Self.vectors()["updateCases"] as? [[String: Any]]) {
            let now = try #require((vector["now"] as? NSNumber)?.int64Value)
            let values = try Self.values(vector["values"])
            let marks = Follows.marks(values, now: now).mapValues(\.rawValue)
            #expect(try Self.canonical(marks) == Self.canonical(vector["marks"]!), "\(vector["name"]!)")
            #expect(Follows.pruned(values, now: now) == (try Self.values(vector["kept"])), "\(vector["name"]!)")
        }
    }

    @Test("two devices converge on follows and marks through the groups; another profile holds none")
    func devicesConverge() throws {
        let tv = try #require(UserDefaults(suiteName: "follows-tv-\(UUID())"))
        let phone = try #require(UserDefaults(suiteName: "follows-phone-\(UUID())"))
        let kid = try #require(UserDefaults(suiteName: "follows-kid-\(UUID())"))
        let followed = Date(timeIntervalSince1970: 1_794_312_000)
        FollowDefaults.setFollow("tv:1399", true, in: tv, now: followed)
        FollowDefaults.setFollow("tv:1399", true, in: tv, now: followed.addingTimeInterval(60))
        FollowDefaults.apply(FollowDefaults.settings(tv), to: phone)
        #expect(FollowDefaults.follows(phone) == ["tv:1399": 1_794_312_000_000])

        FollowDefaults.mark(["episode:tv:1399:8:5"], .read, in: phone)
        FollowDefaults.apply(FollowDefaults.settings(phone), to: tv)
        #expect(FollowDefaults.marks(tv) == ["episode:tv:1399:8:5": .read])

        FollowDefaults.setFollow("tv:1399", false, in: tv)
        #expect(FollowDefaults.settings(tv)[Follows.followsRow]?["tv:1399"] == .some(nil))
        FollowDefaults.apply(FollowDefaults.settings(tv), to: phone)
        #expect(FollowDefaults.follows(phone).isEmpty)
        #expect(FollowDefaults.follows(kid).isEmpty && FollowDefaults.marks(kid).isEmpty)

        // A mark older than retention is no longer handed to the log.
        FollowDefaults.mark(["release:movie:550"], .dismissed, in: tv, now: followed)
        #expect(FollowDefaults.marks(tv, now: followed.addingTimeInterval(181 * 86_400))["release:movie:550"] == nil)
    }

    @Test("every device derives the events den-spec lists")
    func deriveCases() throws {
        for vector in try #require(Self.vectors()["deriveCases"] as? [[String: Any]]) {
            let follows = Follows.active(try Self.values(vector["follows"]).mapValues(\.value))
            let marks = Follows.marks(try Self.values(vector["marks"]),
                                      now: (vector["now"] as? NSNumber)?.int64Value ?? 0)
            let today = try #require(vector["today"] as? String)
            let derived = Follows.derive(today: today, follows: follows,
                                         facts: Self.facts(vector["facts"] as? [String: Any] ?? [:], today: today),
                                         marks: marks)
            #expect(try Self.canonical(Self.json(derived)) == Self.canonical(vector["expected"]!),
                    "\(vector["name"]!)")
        }
    }

    @Test("Home's row lists each followed title once, newest first; opening one marks it read and drops it")
    func homeRowDropsOpenedTitle() throws {
        let defaults = try #require(UserDefaults(suiteName: "follows-home-\(UUID())"))
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        FollowDefaults.setFollow("tv:1399", true, in: defaults, now: since)
        FollowDefaults.setFollow("movie:550", true, in: defaults, now: since)
        let facts = UpdateFacts(
            airing: [1399: .init(source: "tmdb", observedAt: 0,
                                 episodes: [.init(season: 8, episode: 5, date: "2026-11-25")],
                                 premiere: (season: 9, date: "2026-12-15"))],
            released: [1399: EpisodeCoord(season: 8, episode: 5)],
            films: [550: .init(date: "2026-11-20", observedAt: 0)])
        func derived() -> UpdatesList {
            Follows.derive(today: "2026-11-27", follows: FollowDefaults.follows(defaults), facts: facts,
                           marks: FollowDefaults.marks(defaults))
        }

        let series = WireTitle(type: .tv, id: 1399)
        #expect(derived().events.map(\.id) == ["returns:tv:1399:9", "episode:tv:1399:8:5", "release:movie:550"])
        #expect(derived().homeRow.map(\.title) == [series, WireTitle(type: .movie, id: 550)])

        let opened = derived().unread(of: series)
        #expect(opened == ["returns:tv:1399:9", "episode:tv:1399:8:5"])
        FollowDefaults.mark(opened, .read, in: defaults)

        let seriesEvents = derived().events.filter { $0.title == series }
        #expect(seriesEvents.count == 2 && seriesEvents.allSatisfy { $0.read })
        #expect(derived().homeRow.map(\.id) == ["release:movie:550"])
        #expect(derived().unread(of: series).isEmpty, "opening it again writes nothing")
    }
}
