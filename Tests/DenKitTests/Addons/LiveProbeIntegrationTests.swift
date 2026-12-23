import Foundation
import Testing
@testable import DenKit

/// End-to-end over a REAL response from the deployed addon: the exact bytes den-scout 0.4.0 returns for
/// the Swedish series that started this, decoded the way the app decodes them, judged the way the app
/// judges them. The two releases here are the ones that matter — an Italian dub, and the untagged original.
@Suite("A real 0.4.0 response is judged correctly")
struct LiveProbeIntegrationTests {
    private let base = URL(string: "https://scout.example")!

    /// Decoded through the real client, so this exercises the wire path the app actually uses rather than
    /// a hand-built metadata struct.
    private func streams() async throws -> [RankedStream] {
        let mock = MockHTTPClient().on("/stream/", .ok(try Fixtures.data("addons/sandhamn-live.json")))
        let raw = try await AddonClient(httpClient: mock, baseURL: base).streams(type: .tv,
                                                                                id: "tt1846197:1:1")
        return raw.map { AddonResolver.rankedStream($0) }
    }

    @Test("the Italian release is called a dub, and the untagged one is not")
    func test_verdicts() async throws {
        let all = try await streams()
        #expect(all.count == 2)

        let italian = try #require(all.first { $0.metadata.audioLanguages == ["it"] })
        #expect(AudioJudgement.verdict(for: italian.metadata, original: "sv") == .dubbed(only: "it"))

        // No language tag at all — the muxer didn't say, which for a Swedish release means Swedish far
        // more often than it means a dub. Warning here would cry wolf on ordinary files.
        let untagged = try #require(all.first { $0.metadata.untaggedAudioTracks > 0 })
        #expect(AudioJudgement.verdict(for: untagged.metadata, original: "sv") == .wanted)
    }

    @Test("the probe's own facts reached the app: codec and channels came off the file")
    func test_probedFactsSurvive() async throws {
        let all = try await streams()
        let allProbed = all.allSatisfy { $0.metadata.wasProbed }
        #expect(allProbed)
        #expect(all.contains { $0.metadata.audioChannels == "2.0" })
    }
}
