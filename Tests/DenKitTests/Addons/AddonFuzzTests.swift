import Foundation
import Testing
@testable import DenKit

/// CC-16 — the addon stream/title parser against hostile input.
///
/// An addon is untrusted: anyone can publish one, and Den installs it on the user's say-so. The decode path
/// already degrades rather than throws by design, so the risk isn't a thrown error — it's a value that
/// *survives* decoding and goes on to size a UI label, name a cache file, or drive a player decision.
///
/// **Deterministic on purpose.** A fuzzer seeded from the clock finds a crash on one CI run and passes on the
/// next, which is worse than no test: nobody can reproduce it and it gets muted. So the corpus is a fixed
/// hand-written set of nasty shapes plus a seeded PRNG walk, and every run parses exactly the same bytes.
@Suite("Addon parser fuzz (CC-16)")
struct AddonFuzzTests {
    private let base = URL(string: "https://addon.example")!

    private func streams(_ json: String) async -> [AddonStream] {
        let mock = MockHTTPClient().on("/stream/", .ok(Data(json.utf8)))
        let client = AddonClient(httpClient: mock, baseURL: base)
        return (try? await client.streams(type: .movie, id: "tt0111161")) ?? []
    }

    /// Every invariant the decoded output must satisfy no matter what came in. Checked after each case, so a
    /// failure names the input that broke it.
    private func assertInvariants(_ streams: [AddonStream], input: String) {
        for stream in streams {
            let meta = stream.serverMetadata ?? StreamMetadata()
            let note = "input: \(input.prefix(160))"
            // Clamps on untrusted strings — these bound what reaches labels and the binge/cache keys.
            #expect((meta.hdrFormat?.count ?? 0) <= 8, "hdrFormat unclamped — \(note)")
            #expect((meta.audio?.count ?? 0) <= 16, "audio unclamped — \(note)")
            #expect((meta.audioCodec?.count ?? 0) <= 12, "audioCodec unclamped — \(note)")
            #expect((meta.audioChannels?.count ?? 0) <= 4, "audioChannels unclamped — \(note)")
            #expect((stream.behaviorHints.filename?.count ?? 0) <= 255, "filename unclamped — \(note)")
            // A stream that survives must be fetchable-shaped. http IS allowed — self-hosted media servers
            // on the LAN serve plain http, and `AddonClient.isLocalHost` deliberately permits RFC-1918. What
            // must never survive is a non-network scheme (file:, javascript:, data:).
            #expect(["http", "https"].contains(stream.url.scheme ?? ""), "bad scheme survived — \(note)")
        }
    }

    // MARK: - Hand-written hostile corpus

    /// Shapes chosen because each one previously *could* have gone wrong somewhere in this path: wrong JSON
    /// types where a string is expected, absurd lengths, unicode that changes length under normalization,
    /// and structural nonsense.
    /// Pulled out so the corpus entries stay inside the line limit and remain single raw literals.
    private static let dup = String(repeating: "B", count: 500)
    private static let deep = String(repeating: #"{"a":"#, count: 200) + "1" + String(repeating: "}", count: 200)

    private static let corpus: [String] = [
        // Not an object / wrong root type.
        "null", "[]", "\"a string\"", "{}", #"{"streams":null}"#, #"{"streams":{}}"#, #"{"streams":[null]}"#,
        // Right shape, wrong field types throughout.
        #"{"streams":[{"url":123,"title":[],"name":{},"behaviorHints":"nope"}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":"not-an-object"}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"resolution":9001,"sizeBytes":"huge"}}]}"#,
        // Absurd string lengths on every clamped field.
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"hdrFormat":"\#(String(repeating: "H", count: 5000))"}}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"audio":"\#(String(repeating: "A", count: 5000))"}}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"audioCodec":"\#(String(repeating: "c", count: 900))"}}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"audioChannels":"\#(String(repeating: "9", count: 900))"}}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","behaviorHints":{"filename":"\#(String(repeating: "f", count: 40_000))"}}]}"#,
        // Unicode that expands/contracts under normalization, plus combining marks and an RTL override —
        // a naive prefix() on the wrong view could split a grapheme or blow the clamp.
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"audio":"éé́́́́́́́́́́ǻ𝔘𝔫𝔦𝔠𝔬𝔡𝔢"}}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"hdrFormat":"\#u{202E}gnk.wolfrevo"}}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","behaviorHints":{"filename":"🎬🎬🎬\#(String(repeating: "🎞", count: 400))"}}]}"#,
        // Numeric extremes — must not overflow or become a negative size.
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"sizeBytes":9223372036854775807}}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"sizeBytes":-1}}]}"#,
        // SSRF / scheme smuggling — none of these may survive as a playable stream.
        #"{"streams":[{"url":"file:///etc/passwd"}]}"#,
        #"{"streams":[{"url":"http://169.254.169.254/latest/meta-data/"}]}"#,
        #"{"streams":[{"url":"javascript:alert(1)"}]}"#,
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"resolution":"2160p"}},{"url":"file:///tmp/evil"}]}"#,
        // Deep nesting: must not stack-overflow or hang.
        #"{"streams":[{"url":"https://a.test/x.mkv","behaviorHints":{"proxyHeaders":{"request":\#(deep)}}}]}"#,
        // Duplicate keys — last-wins in JSONSerialization; must not confuse the clamp.
        #"{"streams":[{"url":"https://a.test/x.mkv","denAttributes":{"audio":"ok","audio":"\#(dup)"}}]}"#,
        // Truncated / malformed JSON.
        #"{"streams":[{"url":"https://a.test/x.mkv""#, #"{"streams":[{"#, "\u{0}\u{1}\u{2}",
    ]

    @Test("the hand-written hostile corpus never breaks an invariant")
    func test_corpus() async {
        for input in Self.corpus {
            assertInvariants(await streams(input), input: input)
        }
    }

    @Test("non-network schemes never survive decoding")
    func test_schemeGuardHolds() async {
        // Called out separately from the invariant sweep so a regression here reads as what it is.
        for url in ["file:///etc/passwd", "javascript:alert(1)", "ftp://a.test/x.mkv",
                    "data:video/mp4;base64,AAAA", "about:blank"] {
            #expect(await streams(#"{"streams":[{"url":"\#(url)"}]}"#).isEmpty,
                    "\(url) survived the scheme guard")
        }
    }

    @Test("stream URLs are scheme-guarded but NOT host-guarded — unlike addon manifest URLs")
    func test_streamHostsAreNotRestricted() async {
        // Documenting real, current behaviour rather than asserting a wish. `acceptsAddonURL` host-restricts
        // which addons you may INSTALL (https anywhere, http only to localhost/RFC-1918), but a stream URL an
        // installed addon returns is only checked for scheme. So an addon can point playback at any host,
        // including link-local (169.254.0.0/16, the cloud-metadata range) which `isLocalHost` does NOT list.
        // On a TV that is a LAN-probing surface rather than a metadata-theft one, and an installed addon is
        // already trusted to hand you URLs — but if this should be tightened, this test is where it changes.
        let decoded = await streams(#"{"streams":[{"url":"http://169.254.169.254/latest/meta-data/"}]}"#)
        #expect(decoded.count == 1)
        #expect(!AddonClient.acceptsAddonURL(URL(string: "http://169.254.169.254/")!),
                "the same host would be refused as an ADDON url")
    }

    @Test("a public name with numeric labels is not a LAN address")
    func test_numericLabelsInAPublicNameAreNotLAN() {
        #expect(!AddonClient.acceptsAddonURL(URL(string: "http://10.0.0.1.attacker.tld/manifest.json")!))
        #expect(!AddonClient.acceptsAddonURL(URL(string: "http://192.168.1.300/manifest.json")!))
        #expect(AddonClient.acceptsAddonURL(URL(string: "http://192.168.1.10:8080/manifest.json")!))
        #expect(AddonClient.acceptsAddonURL(URL(string: "http://10.0.0.1/manifest.json")!))
    }

    // MARK: - Seeded walk

    /// A tiny reproducible PRNG. Seeded from a constant so the generated corpus is identical on every run and
    /// on every machine — a failure is reproducible by construction.
    private struct Seeded: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
    }

    @Test("a seeded walk over generated release names holds every invariant")
    func test_seededWalk() async {
        var rng = Seeded(seed: 0xCC16_D0DE)
        let fragments = ["2160p", "1080p", "REMUX", "BluRay", "WEB-DL", "HDR10+", "DV", "Atmos", "DTS:X",
                         "7.1", "x265", "\"", "\\", "{", "}", "\u{202E}", "🎞", "é", String(repeating: "Z", count: 300)]
        for _ in 0..<250 {
            let name = (0..<Int.random(in: 1...12, using: &rng))
                .map { _ in fragments.randomElement(using: &rng)! }
                .joined(separator: ".")
            // Escape it into JSON properly — the point is to fuzz the PARSER's handling of the value, not to
            // generate invalid JSON (that is what the malformed entries in `corpus` are for).
            guard let wrapped = try? JSONSerialization.data(withJSONObject: [name]) else { continue }
            let escaped = String(decoding: wrapped, as: UTF8.self).dropFirst().dropLast()
            let json = #"""
            {"streams":[{"url":"https://a.test/x.mkv","title":\#(escaped),
              "behaviorHints":{"filename":\#(escaped)},
              "denAttributes":{"audio":\#(escaped),"hdrFormat":\#(escaped)}}]}
            """#
            assertInvariants(await streams(json), input: json)
        }
    }
}
