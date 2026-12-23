import Foundation
import Testing
@testable import DenKit

@Suite("Source presentation v1")
struct SourcePresentationTests {
    @Test("preparation stays display-only until a client owns the neutral job")
    func preparationRequiresJobOwnership() {
        let preparation = SourceControl(
            sourceOptionID: "source-preparing", contentRef: "content-opaque",
            readiness: .preparing, actions: [.prepare]
        )

        let gated = preparation.gatedForPreparationJobs(owned: false)
        #expect(gated.primaryAction == nil)
        #expect(gated.sourceOptionID == preparation.sourceOptionID)
        #expect(gated.contentRef == preparation.contentRef)
        #expect(gated.readiness == .preparing)
        #expect(preparation.gatedForPreparationJobs(owned: true) == preparation)

        let playable = SourceControl(
            sourceOptionID: "source-ready", contentRef: "content-opaque",
            readiness: .ready, actions: [.play]
        )
        #expect(playable.gatedForPreparationJobs(owned: false) == playable)
    }

    private let base = URL(string: "https://hearth.example/config")!
    /// Source presentation is a Den extension, asked only of the validated Hearth install.
    private func hearth(_ http: MockHTTPClient, locale: String) -> AddonClient {
        AddonClient(httpClient: http, baseURL: base, hearthManifestURL: base.appendingPathComponent("manifest.json"),
                    sourcePresentationLocale: locale)
    }
    private func decode(_ body: String, locale: String = "en-US") async throws
        -> (streams: [AddonStream], http: MockHTTPClient) {
        let http = MockHTTPClient().on("/stream/movie/", .json(body))
        let client = hearth(http, locale: locale)
        return (try await client.streams(type: .movie, id: "tt1"), http)
    }
    @Test("localized copy is verbatim and all neutral readiness controls map to the remote")
    func readinessAndCopy() async throws {
        let json = #"""
        {"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"en-US"},"streams":[
          {"name":"4K HDR","description":"Ready to play","title":"legacy ready","url":"https://media.invalid/ready",
           "attributes":{"cached":true},"denSource":{"contentRef":"video-opaque",
           "sourceOptionId":"src_ready","readiness":"ready","actions":["play"]}},
          {"name":"1080p","description":"Preparing\nSource","url":"https://media.invalid/preparing",
           "denSource":{"contentRef":"video-opaque","sourceOptionId":"src_preparing","readiness":"preparing","actions":[]}},
          {"name":"1080p","description":"Not available yet","url":"https://media.invalid/unavailable",
           "denSource":{"contentRef":"video-opaque","sourceOptionId":"src_unavailable","readiness":"unavailable","actions":["prepare"]}},
          {"name":"720p","description":"Availability unknown","url":"https://media.invalid/unknown",
           "denSource":{"contentRef":"video-opaque","sourceOptionId":"src_unknown","readiness":"unknown","actions":[]}}
        ]}
        """#
        let (streams, http) = try await decode(json)
        #expect(streams.map(\.presentation?.description) == [
            "Ready to play", "Preparing\nSource", "Not available yet", "Availability unknown",
        ])
        #expect(streams.map(\.sourceControl?.readiness) == [.ready, .preparing, .unavailable, .unknown])
        #expect(streams.map(\.sourceControl?.primaryAction) == [.play, nil, .prepare, nil])
        #expect(streams[0].sourceControl?.sourceOptionID == "src_ready")
        #expect(streams[0].sourceControl?.contentRef == "video-opaque")
        #expect(streams[0].presentation?.accessibilityLabel == "4K HDR\nReady to play")
        #expect(streams[1].presentation?.accessibilityLabel == "1080p\nPreparing\nSource",
                "VoiceOver preserves producer line breaks")
        #expect(http.requestCount == 1, "opening the picker performs only the existing source-list request")
        #expect(http.requestedURLs[0].contains("denInterfaceLocale=en-US"))
        #expect(http.requestedURLs[0].contains("denSourcePresentationClient=1"))
    }

    @Test("structured playback facts survive and presentation cannot affect measured-rate inputs")
    func structuredFactsAreIndependent() async throws {
        func response(description: String) -> String {
            #"""
            {"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"en-US"},"streams":[
              {"name":"4K HDR","description":"\#(description)","title":"legacy","url":"https://media.invalid/a.mkv",
               "attributes":{"resolution":"2160p","cached":true,"probed":true},
               "behaviorHints":{"bingeGroup":"series:continuity-7"},
               "denSource":{"contentRef":"video-opaque","sourceOptionId":"src_a","readiness":"ready","actions":["play"],"media":{
                 "container":"mkv","videoCodec":"hevc","audioCodecs":["eac3"],
                 "frameRate":{"numerator":24000,"denominator":1001},"languages":["en","sv"],
                 "sizeBytes":12884901888}}}
            ]}
            """#
        }
        let first = try #require(try await decode(response(description: "Available")).streams.first)
        let changed = try #require(try await decode(response(description: "Ready to play")).streams.first)

        #expect(first.presentation != changed.presentation)
        #expect(first.sourceControl == changed.sourceControl)
        #expect(first.serverMetadata == changed.serverMetadata)
        let metadata = try #require(changed.serverMetadata)
        #expect(metadata.container == "mkv")
        #expect(metadata.videoCodec == .hevc)
        #expect(metadata.audioCodec == "eac3")
        #expect(metadata.frameRate == 24_000.0 / 1_001.0)
        #expect(metadata.audioLanguages == ["en", "sv"])
        #expect(metadata.sizeBytes == 12_884_901_888)
        #expect(changed.behaviorHints.bingeGroup == "series:continuity-7")
        let ranked = AddonResolver.rankedStream(
            changed, hearthManifestURL: base.appendingPathComponent("manifest.json")
        )
        #expect(ranked.hearthPlaybackSource?.baseURL.host == base.host)
        #expect(ranked.hearthPlaybackSource?.baseURL.path.split(separator: "/") == base.path.split(separator: "/"))
        #expect(ranked.hearthPlaybackSource?.contentRef == "video-opaque")
        #expect(ranked.hearthPlaybackSource?.sourceOptionID == "src_a")
    }

    @Test("legacy title and advertised standard-stream fallbacks stay distinct")
    func fallbacks() async throws {
        let legacy = try #require(try await decode(
            #"{"streams":[{"title":"1080p\nLegacy provider copy","url":"https://media.invalid/legacy"}]}"#
        ).streams.first)
        #expect(legacy.title == "1080p\nLegacy provider copy")
        #expect(legacy.presentation == nil)
        #expect(legacy.sourceControl == nil, "legacy URLs keep their existing playback controls")

        let advertised = try #require(try await decode(#"""
        {"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"en-US"},"streams":[
          {"title":"1080p\nStandard addon source","url":"https://media.invalid/standard"}
        ]}
        """#).streams.first)
        #expect(advertised.presentation == SourcePresentation(legacyTitle: "1080p\nStandard addon source"))
        #expect(advertised.sourceControl == .unknown)
        #expect(advertised.sourceControl?.primaryAction == nil,
                "a missing extension never silently plays or prepares")
    }

    @Test("refresh adds only fresh=1 to the same localized read-only list request")
    func refreshRequest() async throws {
        let body = #"{"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"sv-SE"},"streams":[]}"#
        let http = MockHTTPClient().on("/stream/movie/", .json(body))
        let client = hearth(http, locale: "sv-SE")

        _ = try await client.streamsResult(type: .movie, id: "tt1")
        let refreshed = try await client.streamsResult(type: .movie, id: "tt1", fresh: true)

        #expect(http.requestCount == 2, "neither open nor refresh starts a second operation")
        #expect(http.requestedURLs[0].contains("denInterfaceLocale=sv-SE"))
        #expect(http.requestedURLs[1].contains("denInterfaceLocale=sv-SE"))
        #expect(http.requestedURLs[1].contains("fresh=1"))
        #expect(refreshed.cacheWarm != nil, "the existing explicitly owned bounded warm remains available")
        #expect(http.requestCount == 2, "the warm is not started by listing")
    }

    @Test("HTTP and advertised incompatibility survive resolver fan-out as update required")
    func updateRequired() async {
        let incompatibleAdvertisement = #"{"denSourcePresentation":{"version":2,"minimumClientVersion":2,"interfaceLocale":"en-US"},"streams":[{"url":"https://media.invalid/a"}]}"#
        for stub in [MockHTTPClient.Stub.status(426), .json(incompatibleAdvertisement)] {
            let http = MockHTTPClient().on("/stream/movie/", stub)
            let addon = hearth(http, locale: "en-US")
            let resolver = AddonResolver(
                addons: [addon],
                idResolver: IDResolver(source: AddonResolverTests.FakeIDSource(imdb: IMDbID("tt1")))
            )

            let result = await resolver.resolveResult(MediaIdentifier(1, .movie))
            #expect(result.sourcePresentationUpdateRequired)
            #expect(result.cacheWarm == nil)
            #expect(result.outcome == .undetermined, "no incompatible rows are interpreted")
        }
    }
}
