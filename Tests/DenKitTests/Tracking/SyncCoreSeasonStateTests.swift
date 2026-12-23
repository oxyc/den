import Foundation
import Testing
@testable import DenKit

@Suite("Shared season projection")
struct SyncCoreSeasonStateTests {
    private let device = "aaaaaaaaaaaaaaaa"
    private let now = Date(timeIntervalSince1970: 4)

    private func stamp(_ milliseconds: Int) -> JSONValue {
        .array([.number(Double(milliseconds)), .number(0), .string(device)])
    }

    private func episodeNumbers(_ count: Int) -> [Int] {
        Array(1..<count) + [99_999]
    }

    private func season(_ count: Int) -> JSONValue {
        var episodes: [String: JSONValue] = [:]
        for episode in episodeNumbers(count) {
            let time = episode == 1 ? 1_900 : 2_000 + episode
            let register: [String: JSONValue]
            switch episode % 5 {
            case 0:
                register = ["imported": .bool(true), "plays": .object([:]), "cleared": .null,
                            "progress": .null]
            case 1:
                register = ["imported": .bool(false), "plays": .object(["0": .number(Double(time))]),
                            "cleared": .null,
                            "progress": .object(["value": .number(1), "at": stamp(time),
                                                 "viewing": .number(0)])]
            case 2:
                register = ["imported": .bool(false), "plays": .object([:]), "cleared": .null,
                            "progress": .object(["value": .number(0.5), "at": stamp(time),
                                                 "viewing": .number(3), "seconds": .number(900)])]
            case 3:
                register = ["imported": .bool(false), "plays": .object(["2": .number(Double(time - 1))]),
                            "cleared": .array([.number(2), stamp(time)]), "progress": .null]
            default:
                register = ["imported": .bool(false), "plays": .object([:]), "cleared": .null,
                            "progress": .object(["value": .number(0.75),
                                                 "at": stamp(86_404_001), "viewing": .number(4)])]
            }
            episodes[String(episode)] = .object(register)
        }
        // Extension-shaped and out-of-range keys remain in the authoritative document, but are not episodes.
        episodes["01"] = .object(["future": .bool(true)])
        episodes["100000"] = .object(["future": .bool(true)])
        return .object([
            "format": .number(4), "kind": .string("season"), "season": .number(2),
            "title": .object(["type": .string("tv"), "id": .number(1399)]),
            "seasonReset": stamp(1_500), "episodes": .object(episodes),
        ])
    }

    private var title: JSONValue {
        .object([
            "format": .number(4), "kind": .string("title"),
            "title": .object(["type": .string("tv"), "id": .number(1399)]),
            "episodesReset": stamp(2_000),
        ])
    }

    private func localState(_ state: SyncCore.EpisodeProjection, episode: Int, inactiveAt: Int64) -> EpisodeState {
        let at = state.resume?.at.t ?? state.watchedAt ?? 0
        var projected = EpisodeState(series: MediaIdentifier(1399, .tv), season: 2, episode: episode)
        if let resume = state.resume {
            projected.progress = resume.value
            projected.progressAt = TitleRow.date(resume.at.t)
            projected.seconds = resume.seconds
        } else if state.watched {
            projected.progress = 1
            projected.progressAt = TitleRow.date(at)
        } else if inactiveAt > 0 {
            projected.unwatchedAt = TitleRow.date(inactiveAt)
        }
        return projected
    }

    @Test("the production adapter replaces 24 or 100 scalar boundaries with one parity batch")
    func productionParityAndCallCount() throws {
        for count in [24, 100] {
            let document = season(count)
            var scalar: [String: SyncCore.EpisodeProjection] = [:]
            for episode in episodeNumbers(count) {
                scalar[String(episode)] = try SyncCore.episodeState(
                    title: title, season: document, episode: String(episode), now: now
                )
            }

            let batch = try SyncCore.seasonState(title: title, season: document, now: now)
            #expect(batch == scalar)
            #expect(batch["01"] == nil)
            #expect(batch["100000"] == nil)
            #expect(batch["2"]?.resume?.seconds == 900)
            #expect(batch["2"]?.resume?.at.d == device)
            #expect(batch["1"]?.watched == false, "the title reset covers an older completion")
            #expect(batch["3"]?.watched == false && batch["3"]?.resume == nil, "clear wins after the play")
            #expect(batch["4"]?.watched == false && batch["4"]?.resume == nil, "a too-future mark is not believed")
            #expect(batch["5"]?.watched == false, "the covering reset clears a timeless imported flag")

            var unresetBody = try #require(document.object)
            unresetBody["seasonReset"] = .null
            let unreset = try SyncCore.seasonState(title: nil, season: .object(unresetBody), now: now)
            #expect(unreset["5"]?.watched == true && unreset["5"]?.watchedAt == nil,
                    "without a covering reset, the imported flag stays timeless")

            let body = try #require(document.object)
            let titleBody = try #require(title.object)
            let seasonDocument = try LibraryDocument(body: body)
            let titleDocument = try LibraryDocument(body: titleBody)
            var boundaryCalls = 0
            let production = try LibraryLog.projectedSeason(
                seasonDocument, titleDocument: titleDocument, now: now
            ) { title, season, now in
                boundaryCalls += 1
                return try SyncCore.seasonState(title: title, season: season, now: now)
            }
            let order = try #require(body["episodes"]?.object).keys
            let expected = order.compactMap { number -> EpisodeState? in
                guard let state = scalar[number], let episode = Int(number) else { return nil }
                let cleared = body["episodes"]?.object?[number]?.object?["cleared"]?.array?.dropFirst().first
                let inactiveAt = max(Int64(cleared?.array?.first?.number ?? 0), 2_000)
                return localState(state, episode: episode, inactiveAt: inactiveAt)
            }
            #expect(production == expected)
            #expect(boundaryCalls == 1)
            #expect(production.map(\.episode) == expected.map(\.episode), "the source document order is unchanged")
        }
    }

    @Test("an absent or empty season has no projections")
    func absentSeason() throws {
        #expect(try SyncCore.seasonState(title: title, season: nil, now: now).isEmpty)
        let empty = JSONValue.object([
            "format": .number(4), "kind": .string("season"), "season": .number(2),
            "title": .object(["type": .string("tv"), "id": .number(1399)]),
            "episodes": .object([:]),
        ])
        #expect(try SyncCore.seasonState(title: title, season: empty, now: now).isEmpty)
    }
}
