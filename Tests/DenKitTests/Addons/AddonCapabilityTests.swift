import Foundation
import Testing
@testable import DenKit

/// den-spec capabilities-v1: the manifest's `denCapabilities`, decoded and judged as the spec's vectors judge it. The
/// cases are the vectors' (`vectors/capabilities-v1.json`), through the real manifest decoder.
private let hearthNames: [AddonCapability] =
    [.playbackSessions, .readResources, .jobs, .activity, .trailers, .wakeController, .segmentScan]

private let specCases: [(String, [AddonCapability])] = [
    (#"{"id":"com.example.streams","resources":["stream"]}"#, []),
    (#"{"id":"com.den.atlas","resources":["dataset","catalog"]}"#, [.dataset]),
    (#"{"id":"com.den.atlas","resources":["dataset","catalog"],"denCapabilities":["dataset"]}"#, [.dataset]),
    (#"{"id":"com.den.hearth","resources":[{"name":"stream"}]}"#, hearthNames),
    (#"{"id":"com.den.hearth","resources":[{"name":"stream"}],"denCapabilities":["playbackSessions","#
        + #""readResources","jobs","activity","trailers","wakeController","segmentScan"]}"#, hearthNames),
    (#"{"id":"com.den.hearth","resources":["stream"],"denCapabilities":["readResources"]}"#, [.readResources]),
    (#"{"id":"com.den.atlas","resources":["dataset"],"denCapabilities":[]}"#, []),
    (#"{"id":"org.example.dataset","resources":["dataset"],"denCapabilities":["dataset"]}"#, [.dataset]),
    (#"{"id":"com.example.next","resources":["meta"],"denCapabilities":["trailers","futureThing","trailers"]}"#,
     [.trailers]),
    (#"{"id":"com.den.atlas","resources":["dataset"],"denCapabilities":"dataset"}"#, [.dataset]),
    (#"{"id":"com.den.hearth","resources":["stream"],"denCapabilities":["jobs",1]}"#, hearthNames),
    (#"{"id":"com.example.streams","resources":["stream"],"denCapabilities":null}"#, []),
    (#"{"id":"com.den.atlas","resources":["dataset"],"denCapabilities":{"dataset":true}}"#, [.dataset]),
]

@Suite("Addon capabilities")
struct AddonCapabilityTests {
    private func manifest(_ json: String) async throws -> AddonManifest {
        let mock = MockHTTPClient().on("/manifest.json", .json(json))
        return try await AddonClient(httpClient: mock, baseURL: URL(string: "https://addon.example/")!).manifest()
    }

    private func supported(_ json: String) async throws -> Set<AddonCapability> {
        let decoded = try await manifest(json)
        return Set(AddonCapability.allCases.filter(decoded.supports))
    }

    @Test("the spec's cases", arguments: specCases)
    func specCase(json: String, expected: [AddonCapability]) async throws {
        #expect(try await supported(json) == Set(expected))
    }

    @Test("a malformed field never costs the manifest its other fields")
    func malformedFieldKeepsTheManifest() async throws {
        let decoded = try await manifest(
            #"{"id":"com.den.atlas","resources":["dataset"],"denInstallId":"i","denCapabilities":{"x":1}}"#)
        #expect(decoded.capabilities == nil)
        #expect(decoded.installID == "i")
        #expect(decoded.resources == ["dataset"])
    }

    @Test("each capability's pre-field id is the one clients compared before")
    func legacyIDs() {
        #expect(AddonCapability.dataset.legacyManifestID == "com.den.atlas")
        for name in hearthNames { #expect(name.legacyManifestID == "com.den.hearth") }
        #expect(Set(AddonCapability.allCases) == Set(hearthNames + [.dataset]))
    }
}
