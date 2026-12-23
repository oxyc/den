import AetherEngine
@testable import Den
@testable import DenKit
import Foundation
import Testing
import UIKit

@Suite("tvOS addon content fixture journey")
@MainActor
struct AddonContentJourneyTests {
    @Test("standard HTTPS-stream non-TMDB fixture completes catalog, detail, playback, and state journey")
    func completeTVOSAddonFixtureJourney() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080/den/cfg1"))
        let authority = "addon:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let http = TVAddonFixtureHTTP(authority: authority)
        let store = AddonReadCatalogStore()
        let ownerContext = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "owner",
            contentPolicy: .init(maximumAge: nil, unknownRatings: .allow, revision: "tv-1")
        )

        await store.refresh(bases: [baseURL], context: ownerContext, http: http)
        #expect(store.shelves.count == 1)
        #expect(store.shelves[0].items.count == 1)
        let item = store.shelves[0].items[0]
        #expect(item.identity == AddonContentIdentity(namespace: authority, type: "series", id: "indie-show"))

        let filtered = try await store.fetchCatalog(
            route: AddonCatalogRoute(baseURL: baseURL, addon: store.shelves[0].addon, catalog: store.shelves[0].catalog),
            arguments: ["genre": .single("Sci-Fi"), "skip": .single("1")],
            context: ownerContext, http: http
        )
        #expect(filtered.count == 1)

        let metadata = try await store.fetchMetadata(
            baseURL: baseURL, identity: item.identity, context: ownerContext, http: http
        )
        let videos = metadata.orderedVideos()
        #expect(videos.map(\.identity.id) == ["indie-show:custom-ep-01"])

        let (answer, subtitles) = await store.fetchPlayback(
            baseURL: baseURL, video: videos[0], context: ownerContext, http: http
        )
        let resolvedAnswer = try #require(answer)
        #expect(subtitles.map(\.language) == ["en"])

        let route = try #require(AddonReadCatalogStore.playRoute(
            baseURL: baseURL, metadata: metadata, video: videos[0],
            answer: resolvedAnswer, subtitles: subtitles, resumeSeconds: 120
        ))
        // Non-TMDB playback leaves mediaID nil so tracker scrobblers never fire,
        // and forwards /read/subtitles onto PlayRoute.
        #expect(route.mediaID == nil)
        #expect(route.addonVideo == videos[0].identity)
        #expect(route.addonSubtitles.map(\.language) == ["en"])
        #expect(!route.addonIsLive)
        #expect(route.startAt == 120)
        #expect(route.hearthPlaybackSources.values.first?.sourceOptionID == "opt-direct-mp4")

        try verifyPersistedAddonState(item: item.identity, video: videos[0].identity)
    }

    @Test("live channels suppress resume and Kid profile fails closed on missing maturity")
    func liveAndKidPolicyEnforcement() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080/den/cfg1"))
        let authority = "addon:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let http = TVAddonFixtureHTTP(authority: authority)
        let store = AddonReadCatalogStore()
        let liveID = AddonContentIdentity(namespace: authority, type: "channel", id: "live-1")
        let liveMeta = HearthReadMetadata(
            identity: liveID, name: "Live Channel",
            behavior: HearthReadBehavior(isLive: true, hasScheduledVideos: true)
        )
        let liveVideo = liveMeta.orderedVideos()[0]
        let answer = HearthReadSourceAnswer(
            sources: [HearthReadSourceOption(
                sourceOptionID: "opt-live", readiness: .ready, actions: ["play"], name: "Live HLS"
            )],
            contentRef: "cref-live"
        )
        let liveRoute = try #require(AddonReadCatalogStore.playRoute(
            baseURL: baseURL, metadata: liveMeta, video: liveVideo, answer: answer, resumeSeconds: 300
        ))
        #expect(liveRoute.addonIsLive)
        #expect(liveRoute.startAt == 0)

        let kidContext = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "kid-1",
            contentPolicy: .init(maximumAge: 10, unknownRatings: .block, revision: "tv-kid")
        )
        let unratedID = AddonContentIdentity(namespace: authority, type: "series", id: "indie-show")
        await #expect(throws: HearthReadClientError.blockedByPolicy) {
            _ = try await store.fetchMetadata(
                baseURL: baseURL, identity: unratedID, context: kidContext, http: http
            )
        }
    }

    @Test("tvOS subtitle menu keeps addon /read/subtitles when Hearth tracks carry only audio")
    func neutralAudioOnlyTracksKeepAddonSubtitlesInMenu() throws {
        let host = PlayerHostController(
            engine: try AetherEngine(), meta: PlayerMeta(),
            onShowStreams: nil, onShowDetails: nil, onExit: {}
        )
        let audioOnly = HearthPlaybackTracks(
            audio: [HearthPlaybackTrack(
                handle: "aud-1", kind: .audio, label: "English", language: "en", delivery: .embedded
            )],
            subtitles: [],
            audioSelection: .init(requested: "aud-1", active: "aud-1", fallback: false),
            subtitleSelection: .init(requested: "off", active: nil, fallback: false)
        )
        let addonSub = PlayerHost.ExternalSub(
            id: "sub-en", language: "en",
            url: try #require(URL(string: "https://fixture.example/en.vtt"))
        )
        host.setNeutralTracks(audioOnly, onAudio: { _ in }, onSubtitle: { _ in })
        host.setSubtitleOptions(
            external: [addonSub], sourceStream: 0, currentStream: 0,
            allowedLanguages: [], maxPerLanguage: 3
        )
        let menus = host.transportBarCustomMenuItems.compactMap { $0 as? UIMenu }
        #expect(menus.contains(where: { $0.title == "Audio Track" }))
        #expect(menus.contains(where: { $0.title == "Subtitles" }))
    }

    private func verifyPersistedAddonState(item: AddonContentIdentity, video: AddonVideoIdentity) throws {
        let suiteName = "tvos-addon-journey-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ownerState = AddonContentStateStore(defaults: defaults)
        ownerState.setSaved(item, saved: true)
        ownerState.setProgress(video, fraction: 0.5, seconds: 600)
        ownerState.recordReceipt(AddonPlaybackReceipt(
            id: "tv-rcpt-1", video: video, progress: 0.96, seconds: 1_150,
            completed: true, endedAt: 1_790_000_500_000
        ))

        let reloaded = AddonContentStateStore(defaults: defaults)
        #expect(reloaded.isSaved(item))
        #expect(reloaded.progress(for: video)?.fraction == 1.0)
        #expect(reloaded.receipts(for: video).first?.video == video)
    }
}

private final class TVAddonFixtureHTTP: HTTPClient, @unchecked Sendable {
    let authority: String
    init(authority: String) { self.authority = authority }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let json: String
        switch url.path {
        case "/den/cfg1/read/addons":
            json = #"""
            {"addons":[{"authority":"\#(authority)","manifestId":"org.fixture.tv","manifestVersion":"1.0.0",
            "name":"TV Fixture","catalogs":[{"type":"series","id":"top","name":"Top Addon",
            "extras":[{"name":"genre","required":false,"choices":["Sci-Fi","Drama"]},
            {"name":"skip","required":false}]}],
            "resources":[{"name":"catalog","types":["series"],"idPrefixes":["indie-"],"support":"tested"}]}]}
            """#
        case "/den/cfg1/read/catalog":
            json = #"""
            {"items":[{"identity":{"namespace":"\#(authority)","type":"series","id":"indie-show"},
            "name":"Indie Show","external":[],"minimumAge":null,"facts":{"releaseInfo":"2026"}}]}
            """#
        case "/den/cfg1/read/metadata":
            json = #"""
            {"identity":{"namespace":"\#(authority)","type":"series","id":"indie-show"},
            "name":"Indie Show","external":[],"minimumAge":null,
            "videos":[{"identity":{"content":{"namespace":"\#(authority)","type":"series","id":"indie-show"},
            "id":"indie-show:custom-ep-01"},"title":"Episode One","season":1,"episode":1}]}
            """#
        case "/den/cfg1/read/sources":
            json = #"""
            {"contentRef":"cref-indie-ep1","externalActions":[],
            "sources":[{"sourceOptionId":"opt-direct-mp4","readiness":"ready","actions":["play"],
            "name":"HTTPS 1080p","media":{"container":"mp4","sizeBytes":250000000}}]}
            """#
        case "/den/cfg1/read/subtitles":
            json = #"""
            {"tracks":[{"id":"sub-en","language":"en","label":"English",
            "delivery":{"url":"https://fixture.example/en.vtt"}}]}
            """#
        default:
            json = "{}"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (Data(json.utf8), response)
    }
}
