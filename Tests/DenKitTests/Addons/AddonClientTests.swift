import Foundation
import Testing
@testable import DenKit

@Suite("AddonClient")
struct AddonClientTests {
    private let base = URL(string: "https://addon.example")!
    private func client(_ mock: MockHTTPClient, base: URL? = nil) -> AddonClient {
        AddonClient(httpClient: mock, baseURL: base ?? self.base)
    }

    @Test("health: degraded JSON decodes; plain-text / non-2xx tolerated as ok (ADDON-02)")
    func test_health() async throws {
        // Standard degraded body → degraded + reason/detail surfaced.
        let degraded = MockHTTPClient().on("/health", .ok(Data(
            #"{"status":"degraded","reason":"indexers","detail":"Sources temporarily unavailable"}"#.utf8)))
        let d = await client(degraded).health()
        #expect(d.degraded)
        #expect(d.reason == "indexers")
        #expect(d.detail == "Sources temporarily unavailable")

        // Standard ok body → not degraded.
        let okJSON = MockHTTPClient().on("/health", .ok(Data(#"{"status":"ok"}"#.utf8)))
        #expect(await client(okJSON).health().degraded == false)

        // Older addon returning plain-text "ok" (not JSON) → tolerated as ok, never throws.
        let plain = MockHTTPClient().on("/health", .ok(Data("ok".utf8)))
        #expect(await client(plain).health().degraded == false)

        // No /health endpoint (404) → tolerated as ok.
        let missing = MockHTTPClient().on("/health", .status(404))
        #expect(await client(missing).health().degraded == false)
    }

    /// A configured install's base carries its config segment, and the addon answers /health at its root.
    @Test("health is asked at the addon's root, not under an install's config segment")
    func test_healthURL() {
        let configured = client(MockHTTPClient(), base: URL(string: "http://192.168.1.10:8080/eyJzZWFsZWQ")!)
        #expect(configured.healthURL == URL(string: "http://192.168.1.10:8080/health")!)
        #expect(client(MockHTTPClient()).healthURL == URL(string: "https://addon.example/health")!)
    }

    @Test("manifest decodes resources + types")
    func test_manifest() async throws {
        let mock = MockHTTPClient().on("/manifest.json", .ok(try Fixtures.data("stremio/manifest.json")))
        let manifest = try await client(mock).manifest()
        #expect(manifest.id == "org.test.addon")
        #expect(manifest.provides("stream"))
        #expect(manifest.provides("subtitles"))
        #expect(manifest.types.contains("series"))
    }

    @Test("a Den addon's install id is read from its manifest; a stock addon has none")
    func test_manifestInstallID() async throws {
        let den = MockHTTPClient().on("/manifest.json", .ok(Data(
            #"{"id":"com.den.hearth","resources":["stream"],"denInstallId":"AAECAwQFBgcICQoLDA0ODw"}"#.utf8)))
        #expect(try await client(den).manifest().installID == "AAECAwQFBgcICQoLDA0ODw")
        let stock = MockHTTPClient().on("/manifest.json", .ok(try Fixtures.data("stremio/manifest.json")))
        #expect(try await client(stock).manifest().installID == nil)
    }

    @Test("a manifest from a retired Den add-on, or from Hearth's first builds, is refused, even while it still answers")
    func test_retiredDenAddon() async throws {
        for (id, resource) in [("com.den.scout", "stream"), ("com.den.subtitles", "subtitles"),
                               ("com.den.reel", "meta"), ("com.den.addon", "stream")] {
            let legacy = MockHTTPClient().on("/manifest.json", .ok(Data(
                #"{"id":"\#(id)","resources":["\#(resource)"]}"#.utf8)))
            await #expect(throws: AddonError.retiredDenAddon, "\(id)") {
                _ = try await client(legacy).manifest()
            }
        }
        let hearth = MockHTTPClient().on("/manifest.json", .ok(Data(
            #"{"id":"com.den.hearth","resources":["stream","subtitles","meta"]}"#.utf8)))
        #expect(try await client(hearth).manifest().resources == ["stream", "subtitles", "meta"])
    }

    @Test("manifest accepts resources-as-objects")
    func test_manifestObjects() async throws {
        let mock = MockHTTPClient().on("/manifest.json", .ok(try Fixtures.data("stremio/manifest_objects.json")))
        let manifest = try await client(mock).manifest()
        #expect(manifest.resources == ["stream"])
    }

    @Test("CC-16: http (non-https) manifest is rejected before any request")
    func test_insecureScheme() async throws {
        let mock = MockHTTPClient()
        await #expect(throws: AddonError.insecureScheme) {
            _ = try await client(mock, base: URL(string: "http://insecure.example")!).manifest()
        }
        #expect(mock.requestCount == 0)
    }

    @Test("manifest missing id → decoding error")
    func test_manifestNoID() async throws {
        let mock = MockHTTPClient().on("/manifest.json", .ok(try Fixtures.data("stremio/manifest_no_id.json")))
        await #expect(throws: AddonError.self) { _ = try await client(mock).manifest() }
    }

    @Test("manifest with empty resources → invalidManifest")
    func test_manifestEmptyResources() async throws {
        let mock = MockHTTPClient().on("/manifest.json", .ok(try Fixtures.data("stremio/manifest_empty_resources.json")))
        await #expect(throws: AddonError.invalidManifest) { _ = try await client(mock).manifest() }
    }

    @Test("streams: http streams kept, infoHash-only dropped, behaviorHints parsed")
    func test_streams() async throws {
        let mock = MockHTTPClient().on("/stream/movie/", .ok(try Fixtures.data("stremio/stream_movie.json")))
        let streams = try await client(mock).streams(type: .movie, id: "tt0137523")
        #expect(streams.count == 2)   // infoHash-only entry dropped
        let first = streams[0]
        #expect(first.url.absoluteString.hasSuffix("movie.mkv"))
        #expect(first.behaviorHints.notWebReady)
        #expect(first.behaviorHints.bingeGroup == "tt0137523")
        #expect(first.behaviorHints.proxyHeaders?["X-Proxy-Auth"] == "tok-fake")
        #expect(first.behaviorHints.videoHash == "8e245d9679d31e12")
    }

    @Test("proxyHeaders drop transport headers and anything carrying control characters")
    func test_proxyHeadersStripTransport() async throws {
        // JSON escapes: the addon's values really contain CR, LF and NUL once decoded.
        let json = #"""
        {"streams":[
          {"url":"https://debrid.example/a.mkv","behaviorHints":{"proxyHeaders":{"request":{"headers":{
            "Authorization":"Bearer tok","User-Agent":"Den",
            "Range":"bytes=0-1048575","range":"bytes=0-","HOST":"evil.example","Connection":"close",
            "Content-Length":"0","TE":"trailers","Transfer-Encoding":"chunked","Upgrade":"h2c",
            "Keep-Alive":"timeout=5","Proxy-Authorization":"Basic eDp5","Proxy-Connection":"keep-alive",
            "Trailer":"X-Checksum"," Range ":"bytes=0-",
            "X-Split":"a\r\nX-Injected: 1","X-Bad\nName":"v","X-Nul":"a\u0000b"}}}}},
          {"url":"https://debrid.example/b.mkv","behaviorHints":{"proxyHeaders":{"request":{"headers":{
            "Range":"bytes=0-"}}}}}
        ]}
        """#
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let streams = try await client(mock).streams(type: .movie, id: "tt1")
        #expect(streams.count == 2)
        #expect(streams[0].behaviorHints.proxyHeaders == ["Authorization": "Bearer tok", "User-Agent": "Den"])
        #expect(streams[1].behaviorHints.proxyHeaders == nil)   // nothing left to send
    }

    @Test("behaviorHints.filename carries the release name, distinct from the display title")
    func test_streamFilename() async throws {
        let json = """
        {"streams":[{"url":"https://cdn.example/play/opaque-token","name":"Scout",
        "title":"4K • REMUX • Atmos • 55 GB",
        "behaviorHints":{"filename":"Movie.2024.2160p.UHD.BluRay.REMUX.HDR.HEVC-GRP.mkv"}}]}
        """
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let stream = try #require(try await client(mock).streams(type: .movie, id: "tt1").first)
        // The picker label and the release name are different things; a subtitle provider ranking on
        // release fit needs the latter, and the URL here is an opaque play token.
        #expect(stream.title == "4K • REMUX • Atmos • 55 GB")
        #expect(stream.behaviorHints.filename == "Movie.2024.2160p.UHD.BluRay.REMUX.HDR.HEVC-GRP.mkv")
    }

    @Test("an absent filename stays nil rather than borrowing the display title")
    func test_streamFilenameAbsent() async throws {
        let json = #"{"streams":[{"url":"https://cdn.example/x.mkv","title":"1080p"}]}"#
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let stream = try #require(try await client(mock).streams(type: .movie, id: "tt1").first)
        #expect(stream.behaviorHints.filename == nil)
    }

    @Test("an overlong filename is clamped — it reaches a subtitle query string")
    func test_streamFilenameClamped() async throws {
        let long = String(repeating: "a", count: 900)
        let json = #"{"streams":[{"url":"https://cdn.example/x.mkv","behaviorHints":{"filename":"\#(long)"}}]}"#
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let stream = try #require(try await client(mock).streams(type: .movie, id: "tt1").first)
        #expect(stream.behaviorHints.filename?.count == 255)
    }

    @Test("`description` is read as the modern replacement for `title`")
    func test_streamDescription() async throws {
        // A modern addon sends only `description`; before this it fell through to `name`.
        let json = #"{"streams":[{"url":"https://cdn.example/x.mkv","name":"Scout","description":"4K • REMUX"}]}"#
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let stream = try #require(try await client(mock).streams(type: .movie, id: "tt1").first)
        #expect(stream.title == "4K • REMUX")
    }

    @Test("`title` still wins when an addon sends both, so existing labels don't change")
    func test_streamDescriptionPrecedence() async throws {
        let json = #"{"streams":[{"url":"https://cdn.example/x.mkv","title":"legacy","description":"modern"}]}"#
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let stream = try #require(try await client(mock).streams(type: .movie, id: "tt1").first)
        #expect(stream.title == "legacy")
    }

    @Test("with neither, the short name is still preferred over a generic label")
    func test_streamNameFallback() async throws {
        let json = #"{"streams":[{"url":"https://cdn.example/x.mkv","name":"Scout"}]}"#
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let stream = try #require(try await client(mock).streams(type: .movie, id: "tt1").first)
        #expect(stream.title == "Scout")
    }

    @Test("addon display `attributes` decode into serverMetadata (no on-device title parse)")
    func test_serverAttributes() async throws {
        // A TrueHD-Atmos-7.1 source: Den bridges it → EAC3 5.1, so `deliveredAudio` must be "5.1"
        // (not "Atmos"/"7.1"). HDR10+ is delivered (universal engine), so it stays "HDR10+".
        let json = """
        {"streams":[{"url":"https://cdn.example/x.mkv","name":"Source","title":"4K • HDR10+ • 18 GB",
        "attributes":{"resolution":"2160p","codec":"hevc","hdr":true,"dolbyVision":false,"hdrFormat":"HDR10+",
        "audio":"Atmos","audioCodec":"truehd","audioChannels":"7.1","atmos":true,"hardcodedSubs":false,"sizeBytes":19327352832,
        "probed":true,"frameRate":23.976}}]}
        """
        let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
        let streams = try await client(mock).streams(type: .movie, id: "tt1")
        let meta = try #require(streams.first?.serverMetadata)
        #expect(meta.frameRate == 23.976)
        #expect(meta.resolution == .uhd4k)
        #expect(meta.videoCodec == .hevc)
        #expect(meta.isHDR)
        #expect(!meta.isDolbyVision)
        #expect(meta.hdrFormat == "HDR10+")
        #expect(meta.audioCodec == "truehd")
        #expect(meta.hasAtmos)
        #expect(meta.deliveredAudio() == "5.1") // TrueHD Atmos bridges down to 5.1
        #expect(meta.sizeBytes == 19_327_352_832)
        #expect(meta.packSizeBytes == nil) // a movie has no pack behind it
    }

    @Test("source attributes accept canonical safe tokens and known WEB-DL casing only")
    func test_sourceAttributeContract() async throws {
        func decoded(_ source: String) async throws -> String? {
            let json = #"{"streams":[{"url":"https://cdn.example/x.mkv","attributes":{"source":"\#(source)"}}]}"#
            let mock = MockHTTPClient().on("/stream/movie/", .ok(Data(json.utf8)))
            return try await client(mock).streams(type: .movie, id: "tt1").first?.serverMetadata?.sourceLabel
        }

        for (wire, display) in [
            ("remux", "REMUX"), ("REMUX", "REMUX"), ("bluray", "BluRay"),
            ("webdl", "WEB-DL"), ("WebDl", "WEB-DL"), ("WEB-DL", "WEB-DL"),
            ("web", "WEB"), ("HDTV", "HDTV"),
        ] {
            let label = try await decoded(wire)
            #expect(label == display, "wire source \(wire)")
        }
        for refused in ["webrip", "dvdrip", "cam", "telesync", "screener", "unknown", "web-dlrip"] {
            let label = try await decoded(refused)
            #expect(label == nil, "wire source \(refused)")
        }
    }

    @Test("a season-pack episode's packSizeBytes decodes beside its own, corrected sizeBytes")
    func test_packSizeBytesDecodes() async throws {
        // Fauda S1E3: Den Scout corrects sizeBytes to the episode once it has probed the resolved file
        // (1,136,580,921 bytes, per den-remux's own log of the same release) and keeps the season pack's
        // indexer-reported total separately.
        let json = """
        {"streams":[{"url":"https://cdn.example/x.mkv","name":"Source","title":"S1E3",
        "attributes":{"resolution":"1080p","sizeBytes":1136580921,"packSizeBytes":68000000000}}]}
        """
        let mock = MockHTTPClient().on("/stream/series/", .ok(Data(json.utf8)))
        let streams = try await client(mock).streams(type: .tv, id: "tt1:1:3")
        let meta = try #require(streams.first?.serverMetadata)
        #expect(meta.sizeBytes == 1_136_580_921)
        #expect(meta.frameRate == nil) // not probed: no rate, never a guessed one
        #expect(meta.packSizeBytes == 68_000_000_000)
    }

    @Test("deliveredAudio: DD+ Atmos keeps Atmos; stream-copy keeps layout; bridged → 5.1, or its layout losslessly")
    func test_deliveredAudio() {
        func meta(_ codec: String?, _ channels: String?, atmos: Bool) -> StreamMetadata {
            var m = StreamMetadata(); m.audioCodec = codec; m.audioChannels = channels; m.hasAtmos = atmos
            return m
        }
        #expect(meta("eac3", "5.1", atmos: true).deliveredAudio() == "Atmos")  // DD+ Atmos survives
        #expect(meta("eac3", "7.1", atmos: false).deliveredAudio() == "7.1")   // DD+ stream-copy
        #expect(meta("ac3", "5.1", atmos: false).deliveredAudio() == "5.1")    // AC3 stream-copy
        #expect(meta("truehd", "7.1", atmos: true).deliveredAudio() == "5.1")  // TrueHD Atmos bridged
        #expect(meta("dtshdma", "7.1", atmos: false).deliveredAudio() == "5.1")// DTS-HD MA bridged
        #expect(meta("dtsx", "7.1", atmos: false).deliveredAudio() == "5.1")   // DTS:X bridged
        #expect(meta("opus", "2.0", atmos: false).deliveredAudio() == "2.0")   // bridging never adds channels
        #expect(meta("mp3", "1.0", atmos: false).deliveredAudio() == "1.0")
        #expect(meta("opus", "5.1", atmos: false).deliveredAudio() == "5.1")
        // On a route that takes 7.1 as PCM the bridge is lossless: the layout survives, Atmos still doesn't.
        #expect(meta("truehd", "7.1", atmos: true).deliveredAudio(losslessBridge: true) == "7.1")
        #expect(meta("dtshdma", "7.1", atmos: false).deliveredAudio(losslessBridge: true) == "7.1")
        #expect(meta("eac3", "5.1", atmos: true).deliveredAudio(losslessBridge: true) == "Atmos")
    }

    @Test("a stream without `attributes` has nil serverMetadata (renders raw title)")
    func test_noServerAttributes() async throws {
        let mock = MockHTTPClient().on("/stream/movie/", .ok(try Fixtures.data("stremio/stream_movie.json")))
        let streams = try await client(mock).streams(type: .movie, id: "tt1")
        #expect(streams.first?.serverMetadata == nil)
    }

    @Test("series episode id is keyed tt:S:E in the path")
    func test_streamsEpisodePath() async throws {
        let mock = MockHTTPClient().on("/stream/series/", .ok(try Fixtures.data("stremio/stream_movie.json")))
        _ = try await client(mock).streams(type: .tv, id: "tt0944947:1:1")
        let url = try #require(mock.lastRequest?.url)
        #expect(url.path == "/stream/series/tt0944947:1:1.json")
        #expect(url.absoluteString.contains("/stream/series/tt0944947%3A1%3A1.json"))
    }

    @Test("subtitles decode + carry videoHash query")
    func test_subtitles() async throws {
        let mock = MockHTTPClient().on("/subtitles/movie/", .ok(try Fixtures.data("stremio/subtitles.json")))
        let subs = try await client(mock).subtitles(type: .movie, id: "tt0137523", videoHash: "abc", videoSize: 123)
        #expect(subs.count == 2)
        #expect(subs[0].language == "eng")
        let url = try #require(mock.lastRequest?.url?.absoluteString)
        #expect(url.contains("videoHash=abc"))
    }

    @Test("subtitle partial-dialogue flags survive addon decoding")
    func test_subtitlePartialFlags() async throws {
        let json = #"{"subtitles":[{"id":"1","url":"https://ok.example/a.srt","lang":"eng","foreignPartsOnly":true},{"id":"2","url":"https://ok.example/b.srt","lang":"eng","looksDubbed":true}]}"#
        let mock = MockHTTPClient().on("/subtitles/movie/", .ok(Data(json.utf8)))
        let subs = try await client(mock).subtitles(type: .movie, id: "tt1")
        #expect(subs[0].foreignPartsOnly)
        #expect(!subs[0].looksDubbed)
        #expect(subs[1].looksDubbed)
    }

    @Test("F: a file:// subtitle URL is dropped (SSRF / local-read guard)")
    func test_subtitleSchemeAllowlist() async throws {
        let json = #"{"subtitles":[{"id":"1","url":"https://ok.example/a.srt","lang":"eng"},"#
            + #"{"id":"2","url":"file:///etc/passwd","lang":"eng"}]}"#
        let mock = MockHTTPClient().on("/subtitles/movie/", .ok(Data(json.utf8)))
        let subs = try await client(mock).subtitles(type: .movie, id: "tt1")
        #expect(subs.count == 1)
        #expect(subs.first?.url.scheme == "https")
    }

    @Test("CC-16: oversized response is rejected")
    func test_responseTooLarge() async throws {
        let big = String(repeating: "x", count: 64)
        let mock = MockHTTPClient().on("/manifest.json", .json(big))
        let small = AddonClient(httpClient: mock, baseURL: base, maxResponseBytes: 16)
        await #expect(throws: AddonError.responseTooLarge) { _ = try await small.manifest() }
    }

    @Test("http + transport errors map typed", arguments: [500, 404])
    func test_httpErrors(status: Int) async throws {
        let mock = MockHTTPClient().on("/stream/", .status(status))
        await #expect(throws: AddonError.http(status)) {
            _ = try await client(mock).streams(type: .movie, id: "tt1")
        }
    }
}
