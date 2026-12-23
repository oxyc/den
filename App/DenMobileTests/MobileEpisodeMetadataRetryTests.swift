@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import SwiftUI
import Testing

private actor EpisodeMetadataHTTP: HTTPClient {
    enum Answer { case failure, success, heldSuccess }

    private var answers: [Answer]
    private var held: CheckedContinuation<Void, Never>?
    private(set) var requestCount = 0
    private(set) var isHolding = false

    init(_ answers: [Answer]) { self.answers = answers }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard request.url?.path.contains("/tv/519304/season/1") == true else {
            return response(request, status: 404, body: #"{"status_message":"Not found"}"#)
        }
        requestCount += 1
        let answer = answers.isEmpty ? .success : answers.removeFirst()
        switch answer {
        case .failure:
            return response(request, status: 404, body: #"{"status_message":"Unavailable"}"#)
        case .heldSuccess:
            isHolding = true
            await withCheckedContinuation { held = $0 }
            isHolding = false
            return response(request, status: 200, body: Self.season)
        case .success:
            return response(request, status: 200, body: Self.season)
        }
    }

    func release() {
        held?.resume()
        held = nil
    }

    private func response(_ request: URLRequest, status: Int, body: String) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        )!
        return (Data(body.utf8), response)
    }

    private static let season = #"""
    {"id":1,"season_number":1,"episodes":[
      {"id":11,"episode_number":1,"season_number":1,"name":"Recovered Pilot",
       "overview":"One","still_path":"/one.jpg","air_date":"2020-01-01","runtime":45,"vote_average":8},
      {"id":12,"episode_number":2,"season_number":1,"name":"Recovered Second",
       "overview":"Two","still_path":null,"air_date":"2020-01-08","runtime":46,"vote_average":8}
    ]}
    """#
}

@MainActor
private final class EpisodeMetadataPublicationGate {
    var allowsPublication = true
}

@MainActor
@Suite("Mobile episode metadata Retry", .serialized)
struct MobileEpisodeMetadataRetryTests {
    @Test("the episode section Retry action recovers in place without losing progress or selection")
    func failureThenSuccess() async throws {
        let http = EpisodeMetadataHTTP([.failure, .success])
        try await withRetiredMobileSQLiteFixture(
            { try await makeFixture(http: http) },
            operation: { fixture in
                let initial = await configure(fixture)
                #expect(await http.requestCount == 1)
                #expect(fixture.model.error != nil)
                #expect(initial == fixture.selected)
                #expect(fixture.model.selections.first { $0.coord == fixture.selected }?.progress == 0.4)
                #expect(fixture.model.selectedSeason == 1)

                fixture.section.retryEpisodeMetadataForTesting()
                let recovered = await configure(fixture)

                #expect(await http.requestCount == 2)
                #expect(fixture.model.error == nil)
                #expect(recovered == fixture.selected)
                #expect(fixture.model.episodes.map(\.name) == ["Recovered Pilot", "Recovered Second"])
                #expect(fixture.model.selections.first { $0.coord == fixture.selected }?.progress == 0.4)
                #expect(fixture.model.selectedSeason == 1)
            })
    }

    @Test("a held Retry cannot publish after its presentation loses ownership")
    func cancelledRetryCannotPublish() async throws {
        let http = EpisodeMetadataHTTP([.failure, .heldSuccess])
        try await withRetiredMobileSQLiteFixture(
            { try await makeFixture(http: http) },
            operation: { fixture in
                _ = await configure(fixture)
                #expect(await http.requestCount == 1)
                #expect(fixture.model.error != nil)
                fixture.section.retryEpisodeMetadataForTesting()
                let gate = EpisodeMetadataPublicationGate()
                let retry = Task { await configure(fixture, allowsPublication: { gate.allowsPublication }) }
                guard await waitUntil({ await http.isHolding }) else {
                    retry.cancel()
                    await http.release()
                    Issue.record("the retry never reached the held production HTTP boundary")
                    return
                }

                gate.allowsPublication = false
                retry.cancel()
                await http.release()
                _ = await retry.value

                #expect(await http.requestCount == 2)
                #expect(!fixture.model.isLoadingMetadata)
                #expect(fixture.model.episodes.isEmpty)
                #expect(fixture.model.error != nil)
                #expect(fixture.model.selections.first { $0.coord == fixture.selected }?.progress == 0.4)
            })
    }

    private struct Fixture: MobileSQLiteBackedTestFixture {
        let state: MobileAppState
        let library: LibraryModel
        let detail: MediaDetail
        let context: MobileContentContext
        let section: MobileEpisodeSection
        let model: MobileEpisodePresentation
        let selected: EpisodeCoord
        let root: URL

        var sqliteFixtureOwners: [AnyObject] {
            [state, library, model] + [state.localEpisodes].compactMap { $0 }
        }

        var retireSQLiteFixture: () async -> Void {
            { [weak library, weak episodes = state.localEpisodes] in
                episodes?.setRuntimeActive(false)
                library?.setRuntimeActive(false)
            }
        }

        var removeSQLiteFixture: () throws -> Void {
            let root = root
            return { try FileManager.default.removeItem(at: root) }
        }
    }

    private func makeFixture(http: EpisodeMetadataHTTP) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("den-episode-metadata-retry-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let item = MediaItem(
            identifier: MediaIdentifier(519_304, .tv), title: "Retry Series", overview: "",
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let detail = MediaDetail(
            identifier: item.identifier, title: item.title, overview: "", tagline: nil,
            posterPath: nil, backdropPath: nil, voteAverage: 0, releaseDate: nil,
            genres: [], runtime: nil, status: nil, homepage: nil,
            seasons: [Season(id: TMDBID(1), seasonNumber: 1, name: "Season 1", overview: "",
                             posterPath: nil, episodeCount: 2, airDate: nil)]
        )
        let episodes = try EpisodeLibraryModel(
            path: root.appendingPathComponent("episodes.sqlite").path, deviceID: "metadataretry001"
        )
        let selected = EpisodeCoord(season: 1, episode: 1)
        _ = try await episodes.record(series: item, season: 1, episode: 1, progress: 0.4, seconds: 900)
        _ = try await episodes.record(series: item, season: 1, episode: 2, progress: 0)
        let state = MobileAppState(
            secure: InMemorySecureStore(), http: http,
            edgeURL: URL(string: "https://episode-metadata.test")!,
            testingLibrarySeed: [LibraryRecord(
                id: item.identifier, status: .inProgress, progress: 0.4, addedAt: Date(),
                title: item.title, at: Date()
            )],
            testingEpisodes: episodes
        )
        let library = try #require(state.library)
        await library.refresh()
        let context = MobileContentContext(state: state, library: library)
        let model = MobileEpisodePresentation()
        let section = MobileEpisodeSection(
            state: state, library: library, detail: detail, context: context,
            allowsDiscovery: true, selectedEpisode: .constant(selected), playTargets: [],
            canDownloadSeason: false, downloadPhase: .idle, onPlay: { _ in },
            onPlayOnTV: { _, _ in }, onSources: { _ in }, onRecheckSources: { _ in },
            onBrowseSources: {}, onDownloadSeason: { _ in }, onDownload: nil,
            downloadedEpisodes: [], model: model
        )
        return Fixture(
            state: state, library: library, detail: detail, context: context,
            section: section, model: model, selected: selected, root: root
        )
    }

    private func configure(
        _ fixture: Fixture,
        allowsPublication: @escaping @MainActor () -> Bool = { true }
    ) async -> EpisodeCoord? {
        await fixture.model.configure(
            state: fixture.state, library: fixture.library, detail: fixture.detail,
            context: fixture.context, allowsDiscovery: true, heldSelection: fixture.selected,
            allowsPublication: allowsPublication
        )
    }

    private func waitUntil(_ condition: @escaping @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}
