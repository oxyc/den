@testable import DenKit
import Foundation
import Testing

@Suite("Namespaced addon content identity and read-resources v1")
struct AddonContentIdentityTests {
    @Test("c1 and v1 storage keys match content-identity-v1 spec vectors")
    func storageKeysMatchSpecVectors() {
        let movie = AddonContentIdentity(namespace: "tmdb", type: "movie", id: "550")
        #expect(movie.storageKey == "c1:eyJpZCI6IjU1MCIsIm5hbWVzcGFjZSI6InRtZGIiLCJ0eXBlIjoibW92aWUifQ")
        #expect(movie.tmdbIdentifier == MediaIdentifier(550, .movie))

        let series = AddonContentIdentity(namespace: "tmdb", type: "tv", id: "1399")
        #expect(series.storageKey == "c1:eyJpZCI6IjEzOTkiLCJuYW1lc3BhY2UiOiJ0bWRiIiwidHlwZSI6InR2In0")

        let episode = AddonVideoIdentity(content: series, id: "episode:1:2")
        #expect(
            episode.storageKey
                == "v1:eyJjb250ZW50Ijp7ImlkIjoiMTM5OSIsIm5hbWVzcGFjZSI6InRtZGIiLCJ0eXBlIjoidHYifSwiaWQiOiJlcGlzb2RlOjE6MiJ9"
        )

        let addonA = AddonContentIdentity(
            namespace: "addon:11111111111111111111111111111111", type: "series", id: "shared"
        )
        let addonB = AddonContentIdentity(
            namespace: "addon:22222222222222222222222222222222", type: "series", id: "shared"
        )
        #expect(addonA.isAddonOwned)
        #expect(addonA.tmdbIdentifier == nil)
        #expect(addonA.storageKey != addonB.storageKey)

        let addonVideo = AddonVideoIdentity(content: addonB, id: "shared:1:2")
        let expectedAddonVideoKey = "v1:eyJjb250ZW50Ijp7ImlkIjoic2hhcmVkIiwibmFtZXNwYWNlIjoiYWRkb246"
            + "MjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIiLCJ0eXBlIjoic2VyaWVzIn0sImlkIjoic2hhcmVkOjE6MiJ9"
        #expect(addonVideo.storageKey == expectedAddonVideoKey)
    }

    @Test("tracker resolution enforces content-identity-v1 precedence, uniqueness, and live skipping")
    func trackerResolutionMatchesSpecCases() {
        let tmdbMovie = AddonContentIdentity(namespace: "tmdb", type: "movie", id: "550")
        let imdbTitle = AddonContentIdentity(namespace: "imdb", type: "title", id: "tt0137523")
        let imdbSecond = AddonContentIdentity(namespace: "imdb", type: "title", id: "tt9999999")
        let addonItem = AddonContentIdentity(
            namespace: "addon:11111111111111111111111111111111", type: "movie", id: "local-1"
        )
        let liveMapping = AddonContentIdentity(namespace: "imdb", type: "live", id: "channel-1")

        #expect(AddonTrackerIdentityResolver.resolve(
            primary: tmdbMovie, external: [], supportedNamespaces: ["tmdb"]
        ) == .deliver(tmdbMovie))
        #expect(AddonTrackerIdentityResolver.resolve(
            primary: tmdbMovie, external: [imdbTitle], supportedNamespaces: ["tmdb", "imdb"]
        ) == .deliver(tmdbMovie))
        #expect(AddonTrackerIdentityResolver.resolve(
            primary: addonItem, external: [imdbTitle], supportedNamespaces: ["imdb"]
        ) == .deliver(imdbTitle))
        #expect(AddonTrackerIdentityResolver.resolve(
            primary: addonItem, external: [], supportedNamespaces: ["tmdb", "imdb"]
        ) == .skippedUnsupportedIdentity)
        #expect(AddonTrackerIdentityResolver.resolve(
            primary: addonItem, external: [imdbTitle, imdbSecond], supportedNamespaces: ["imdb"]
        ) == .skippedUnsupportedIdentity)
        #expect(AddonTrackerIdentityResolver.resolve(
            primary: addonItem, external: [liveMapping], supportedNamespaces: ["tmdb", "imdb"]
        ) == .skippedUnsupportedIdentity)
        #expect(AddonTrackerIdentityResolver.resolve(
            primary: addonItem, external: [imdbTitle], supportedNamespaces: ["imdb"], isLive: true
        ) == .skippedUnsupportedIdentity)
    }

    @Test("missing maturity metadata stays unknown and follows Spec profile policy")
    func maturityGateFailsClosedForKidAndAllowsOwnerOrApproved() {
        let item = AddonContentIdentity(
            namespace: "addon:11111111111111111111111111111111", type: "movie", id: "unrated-1"
        )
        let kidGate = AddonContentPolicyGate(maximumAge: 12, unknownRatings: .block)
        let ownerGate = AddonContentPolicyGate(maximumAge: nil, unknownRatings: .allow)
        let approvedKidGate = AddonContentPolicyGate(
            maximumAge: 12, unknownRatings: .block, approvedKeys: [item.storageKey]
        )
        #expect(!kidGate.allows(identity: item, minimumAge: nil))
        #expect(kidGate.allows(identity: item, minimumAge: 7))
        #expect(!kidGate.allows(identity: item, minimumAge: 16))
        #expect(ownerGate.allows(identity: item, minimumAge: nil))
        #expect(approvedKidGate.allows(identity: item, minimumAge: nil))
    }

    @Test("HearthReadClient completes full non-TMDB fixture journey and enforces cutover")
    func hearthReadClientFixtureJourney() async throws {
        let base = try #require(URL(string: "http://192.168.1.40:8080/den/cfg1"))
        let authority = "addon:11111111111111111111111111111111"
        let mock = makeFixtureHTTP(authority: authority)
        let ownerContext = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "owner",
            contentPolicy: .init(maximumAge: nil, unknownRatings: .allow, revision: "r1")
        )
        let client = HearthReadClient(http: mock, baseURL: base, product: .appleTV, context: ownerContext)

        let caps = try await client.capabilities()
        #expect(caps.minimumClientVersion == 1534)
        #expect(caps.minimumLibraryWire == 6)

        let addons = try await client.addons()
        #expect(addons.count == 1)
        #expect(addons[0].unsupportedResources.map(\.name) == ["activity"])

        let catalog = try #require(addons[0].catalogs.first)
        #expect(catalog.supportsPagination)
        #expect(catalog.initialArguments == ["country": .single("UY")])

        let items = try await client.catalog(
            authority: authority, catalog: catalog,
            arguments: ["country": .single("UY"), "search": .single("Space"), "skip": .single("0")]
        )
        #expect(items.count == 1)
        #expect(items[0].identity == AddonContentIdentity(namespace: authority, type: "series", id: "space-9"))

        let meta = try await client.metadata(identity: items[0].identity)
        let videos = meta.orderedVideos()
        #expect(videos.map(\.identity.id) == ["space-9:ep-pilot"])
        #expect(meta.isEpisodic)

        let answer = try await client.sources(video: videos[0].identity)
        let playable = answer.playableSources(baseURL: base)
        #expect(playable.count == 1)
        #expect(playable[0].source.sourceOptionID == "opt-https-1")
        #expect(playable[0].source.contentRef == "cref-space-pilot")

        let subs = try await client.subtitles(video: videos[0].identity)
        #expect(subs.count == 1)
        #expect(subs[0].language == "es")

        // Kid profile with unknownRatings: block fails closed when minimumAge is null
        let kidContext = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "kid-1",
            contentPolicy: .init(maximumAge: 12, unknownRatings: .block, revision: "r2")
        )
        let kidClient = HearthReadClient(http: mock, baseURL: base, product: .appleTV, context: kidContext)
        let kidItems = try await kidClient.catalog(authority: authority, catalog: catalog)
        #expect(kidItems.isEmpty)
        await #expect(throws: HearthReadClientError.blockedByPolicy) {
            _ = try await kidClient.metadata(identity: items[0].identity)
        }
    }

    @Test("live and non-episodic metadata produce deliberate orderedVideos without inventing episodes")
    func liveAndNonEpisodicOrdering() {
        let authority = "addon:33333333333333333333333333333333"
        let liveID = AddonContentIdentity(namespace: authority, type: "channel", id: "news-live")
        let liveMeta = HearthReadMetadata(
            identity: liveID, name: "World News",
            videos: [
                HearthReadVideo(identity: AddonVideoIdentity(content: liveID, id: "prog-0900"), title: "9 AM Show")
            ],
            behavior: HearthReadBehavior(isLive: true, hasScheduledVideos: true)
        )
        let liveVideos = liveMeta.orderedVideos()
        #expect(liveVideos.count == 1)
        #expect(liveVideos[0].identity == AddonVideoIdentity(content: liveID, id: "news-live"))
        #expect(liveVideos[0].isLive)

        let filmID = AddonContentIdentity(namespace: authority, type: "movie", id: "indie-42")
        let filmMeta = HearthReadMetadata(
            identity: filmID, name: "Indie Film",
            behavior: HearthReadBehavior(defaultVideo: AddonVideoIdentity(content: filmID, id: "indie-42:cut"))
        )
        let filmVideos = filmMeta.orderedVideos()
        #expect(filmVideos.count == 1)
        #expect(filmVideos[0].identity.id == "indie-42:cut")
        #expect(!filmMeta.isEpisodic)
    }

    @Test("addon-state-v1 preserves namespaced saved state, progress, and receipts through settings round-trip")
    func addonStateRoundTrip() {
        let content = AddonContentIdentity(
            namespace: "addon:11111111111111111111111111111111", type: "series", id: "space-9"
        )
        let video = AddonVideoIdentity(content: content, id: "space-9:ep-pilot")
        var state = AddonContentState()
        state.setSaved(content, saved: true, now: Date(timeIntervalSince1970: 1_790_000_000))
        state.setProgress(video, fraction: 0.45, seconds: 540, now: Date(timeIntervalSince1970: 1_790_000_100))
        let receipt = AddonPlaybackReceipt(
            id: "rcpt-1", video: video, progress: 0.95, seconds: 1_140,
            completed: true, endedAt: 1_790_000_200_000
        )
        state.recordReceipt(receipt)

        let encoded = state.settingsEntries()
        let decoded = AddonContentState.decode(from: encoded)
        #expect(decoded.isSaved(content))
        #expect(decoded.progress(for: video)?.fraction == 1.0)
        #expect(decoded.progress(for: video)?.seconds == 1_140)
        #expect(decoded.receipts[receipt.storageKey]?.video == video)
        #expect(decoded.receipts[receipt.storageKey]?.completed == true)
    }

    @Test("AddonContentStateDefaults preserves remote JSON verbatim and required extras gate detects missing search")
    @MainActor
    func remoteJSONVerbatimAndRequiredExtrasGate() throws {
        let suiteName = "addon-state-verbatim-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let contentA = AddonContentIdentity(
            namespace: "addon:11111111111111111111111111111111", type: "movie", id: "remote-a"
        )
        let contentB = AddonContentIdentity(
            namespace: "addon:11111111111111111111111111111111", type: "movie", id: "local-b"
        )
        // Intentionally unsorted key order (as produced by Den Web)
        let remoteRaw = #"{"updatedAt":1790000000000,"saved":true,"kind":"saved","content":"#
            + #"{"namespace":"addon:11111111111111111111111111111111","type":"movie","id":"remote-a"}}"#
        AddonContentStateDefaults.apply(
            [AddonContentState.rowName: [contentA.storageKey: .string(remoteRaw)]],
            to: defaults
        )
        let store = AddonContentStateStore(defaults: defaults)
        #expect(store.isSaved(contentA))
        store.setSaved(contentB, saved: true)

        let exported = AddonContentStateDefaults.settings(defaults)[AddonContentState.rowName] ?? [:]
        #expect(exported[contentA.storageKey] == .string(remoteRaw))
        #expect(store.isSaved(contentA))
        #expect(store.isSaved(contentB))

        let searchOnly = HearthReadCatalog(
            type: "movie", catalogID: "search", name: "Search",
            extras: [HearthReadExtra(name: "search", required: true)]
        )
        #expect(searchOnly.hasMissingRequiredExtras(in: searchOnly.initialArguments))
        #expect(!searchOnly.hasMissingRequiredExtras(in: ["search": .single("dune")]))
    }

    @Test("read-resources wire metadata decodes behavior.defaultVideoId for orderedVideos")
    func defaultVideoIdWireDecode() async throws {
        let baseURL = try #require(URL(string: "http://192.168.1.40:8080/den/cfg1"))
        let authority = "addon:deadbeefdeadbeefdeadbeefdeadbeef"
        let liveID = AddonContentIdentity(namespace: authority, type: "channel", id: "live-news")
        let metaJSON = #"""
        {"identity":{"namespace":"\#(authority)","type":"channel","id":"live-news"},
        "name":"Live News","external":[],"minimumAge":null,
        "behavior":{"defaultVideoId":"live-news:feed-hd","isLive":true,"hasScheduledVideos":false}}
        """#
        let http = MockHTTPClient().on("/read/metadata", .json(metaJSON))
        let context = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "owner",
            contentPolicy: .init(maximumAge: nil, unknownRatings: .allow, revision: "r1")
        )
        let client = HearthReadClient(http: http, baseURL: baseURL, product: .appleTV, context: context)
        let metadata = try await client.metadata(identity: liveID)
        #expect(metadata.behavior.defaultVideo == AddonVideoIdentity(content: liveID, id: "live-news:feed-hd"))
        #expect(metadata.behavior.isLive)
        #expect(metadata.orderedVideos().map(\.identity.id) == ["live-news:feed-hd"])
    }

    @Test("AddonContentStateStore.merge preserves unsynced local saves, progress, and receipts")
    @MainActor
    func mergePreservesUnsyncedLocalMutations() throws {
        let suiteName = "addon-state-merge-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authority = "addon:11111111111111111111111111111111"
        let localOnly = AddonContentIdentity(namespace: authority, type: "movie", id: "offline-save")
        let shared = AddonContentIdentity(namespace: authority, type: "movie", id: "shared-item")
        let video = AddonVideoIdentity(content: localOnly, id: "offline-save:main")
        let t1 = Date(timeIntervalSince1970: 1_790_000_100)
        let t2 = Date(timeIntervalSince1970: 1_790_000_200)

        let store = AddonContentStateStore(defaults: defaults)
        store.setSaved(localOnly, saved: true, now: t2)
        store.setSaved(shared, saved: false, now: t1)
        store.setProgress(video, fraction: 0.45, seconds: 540, now: t2)
        let localReceipt = AddonPlaybackReceipt(
            id: "rcpt-local", video: video, progress: 0.45, seconds: 540,
            completed: false, endedAt: 1_790_000_200_000
        )
        store.recordReceipt(localReceipt)

        var remote = AddonContentState()
        remote.setSaved(shared, saved: true, now: t2)
        let pending = store.merge(remote)
        let pendingKeys = Set(pending.map(\.0))
        #expect(store.isSaved(localOnly))
        #expect(store.isSaved(shared))
        #expect(store.progress(for: video)?.seconds == 540)
        #expect(store.receipts(for: video).map(\.id) == ["rcpt-local"])
        #expect(pendingKeys.contains(localOnly.storageKey))
        #expect(pendingKeys.contains(video.storageKey))
        #expect(pendingKeys.contains(localReceipt.storageKey))
        #expect(!pendingKeys.contains(shared.storageKey))
    }

    private func makeFixtureHTTP(authority: String) -> MockHTTPClient {
        let addonsJSON = #"""
        {"addons":[{"authority":"\#(authority)","manifestId":"org.fixture.stock","manifestVersion":"1.0.0",
        "name":"Fixture Stock","catalogs":[{"type":"series","id":"featured","name":"Featured",
        "extras":[{"name":"country","required":true,"choices":["UY","US"]},
        {"name":"search","required":false},{"name":"skip","required":false}]}],
        "resources":[{"name":"catalog","types":["series"],"idPrefixes":["space-"],"support":"tested"},
        {"name":"activity","types":["series"],"idPrefixes":["space-"],"support":"declared"}]}]}
        """#
        let catalogJSON = #"""
        {"items":[{"identity":{"namespace":"\#(authority)","type":"series","id":"space-9"},
        "name":"Space Nine","external":[],"minimumAge":null,"facts":{"releaseInfo":"2026"}}]}
        """#
        let metaJSON = #"""
        {"identity":{"namespace":"\#(authority)","type":"series","id":"space-9"},
        "name":"Space Nine","external":[],"minimumAge":null,
        "facts":{"description":"Deep space story","releaseInfo":"2026"},
        "videos":[{"identity":{"content":{"namespace":"\#(authority)","type":"series","id":"space-9"},
        "id":"space-9:ep-pilot"},"title":"Pilot","season":1,"episode":1}]}
        """#
        let sourcesJSON = #"""
        {"contentRef":"cref-space-pilot","externalActions":[],
        "sources":[{"sourceOptionId":"opt-https-1","readiness":"ready","actions":["play"],
        "name":"Direct HTTPS 1080p","media":{"container":"mp4","sizeBytes":500000000}}]}
        """#
        let subsJSON = #"""
        {"tracks":[{"id":"sub-es-1","language":"es","label":"Spanish",
        "delivery":{"url":"https://fixture.example/subs/pilot.vtt"}}]}
        """#
        return MockHTTPClient()
            .on("/read/capabilities", .json(
                #"{"v":1,"readResources":1,"minimumClientVersion":1534,"minimumLibraryWire":6}"#
            ))
            .on("/read/addons", .json(addonsJSON))
            .on("/read/catalog", .json(catalogJSON))
            .on("/read/metadata", .json(metaJSON))
            .on("/read/sources", .json(sourcesJSON))
            .on("/read/subtitles", .json(subsJSON))
    }
}
