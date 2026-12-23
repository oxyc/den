@testable import DenKit
import Foundation
import Testing

private struct SourcePresentationFixture: Decodable {
    struct Case: Decodable {
        struct Request: Decodable { let interfaceLocale: String }
        struct Expected: Decodable {
            let readiness: String
            let actions: [String]
            let display: Display
        }
        let name: String
        let request: Request
        let response: JSONValue
        let expected: [Expected]
    }
    struct Display: Decodable { let name, description, legacyTitle: String? }
    let cases: [Case]
}

private struct ContentIdentityFixture: Decodable {
    struct ContentCase: Decodable { let name: String; let identity: AddonContentIdentity; let key: String }
    struct VideoCase: Decodable { let name: String; let identity: AddonVideoIdentity; let key: String }
    struct TrackerCase: Decodable {
        let name: String
        let supported: [String]
        let primary: AddonContentIdentity?
        let external: [AddonContentIdentity]
        let outcome: String
    }
    struct MaturityCase: Decodable {
        let name: String
        let minimumAge: Int?
        let unknownRatings: String
        let outcome: String
    }
    let contentCases: [ContentCase]
    let videoCases: [VideoCase]
    let trackerCases: [TrackerCase]
    let maturityCases: [MaturityCase]
}

private struct PlaybackCutoverFixture: Decodable {
    struct CutoverCase: Decodable {
        let name: String
        let client: String
        let expected: [String: JSONValue]
    }
    let cutoverCases: [CutoverCase]
}

private struct JobsVectorFixture: Decodable {
    struct TargetJourney: Decodable {
        struct ExpectedResult: Decodable { let status: Int; let body: JSONValue }
        let expectedResults: [ExpectedResult]
    }
    let targetJourney: TargetJourney
}

private struct ReadResourcesFixture: Decodable {
    struct ManifestCase: Decodable { let expected: JSONValue }
    struct Exchange: Decodable { let name, kind: String; let expected: JSONValue }
    let manifestCase: ManifestCase
    let exchanges: [Exchange]
}

/// Replays the neutral compatibility fixtures from `spec/vectors/` (oxyc/den-spec#118) directly through DenKit's
/// production decoders and clients: source presentation, playback cutover, durable jobs, content identity, and
/// read resources.
@Suite("Neutral compatibility fixtures (den-spec#118)")
struct NeutralCompatibilityFixtureTests {
    private static func specVectorURL(_ name: String) -> URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root.appending(path: "spec/vectors/\(name)")
    }

    @Test("source-presentation-v1 vectors decode verbatim display text and neutral controls")
    func sourcePresentationVectors() async throws {
        let data = try Data(contentsOf: Self.specVectorURL("source-presentation-v1.json"))
        let fixture = try JSONDecoder().decode(SourcePresentationFixture.self, from: data)
        #expect(!fixture.cases.isEmpty)
        let base = try #require(URL(string: "https://hearth.example/den/cfg"))
        for testCase in fixture.cases {
            let encoded = try JSONEncoder().encode(testCase.response)
            let mock = MockHTTPClient().on("/stream/", .ok(encoded))
            let client = AddonClient(
                httpClient: mock, baseURL: base, hearthManifestURL: base.appendingPathComponent("manifest.json"),
                sourcePresentationLocale: testCase.request.interfaceLocale
            )
            let result = try await client.streamsResult(type: .movie, id: "tt0137523")
            #expect(result.streams.count == testCase.expected.count, "\(testCase.name)")
            for (stream, expected) in zip(result.streams, testCase.expected) {
                #expect(stream.sourceControl?.readiness.rawValue == expected.readiness, "\(testCase.name)")
                #expect(
                    Set(stream.sourceControl?.actions.map(\.rawValue) ?? []) == Set(expected.actions),
                    "\(testCase.name)"
                )
                #expect(stream.presentation?.name == expected.display.name, "\(testCase.name)")
                #expect(stream.presentation?.description == expected.display.description, "\(testCase.name)")
                #expect(stream.presentation?.legacyTitle == expected.display.legacyTitle, "\(testCase.name)")
            }
        }
    }

    @Test("content-identity-v1 vectors match storage keys, tracker resolution, and maturity policy")
    func contentIdentityVectors() throws {
        let data = try Data(contentsOf: Self.specVectorURL("content-identity-v1.json"))
        let fixture = try JSONDecoder().decode(ContentIdentityFixture.self, from: data)
        for item in fixture.contentCases { #expect(item.identity.storageKey == item.key, "\(item.name)") }
        for item in fixture.videoCases { #expect(item.identity.storageKey == item.key, "\(item.name)") }
        let fallback = AddonContentIdentity(
            namespace: "addon:11111111111111111111111111111111", type: "movie", id: "unmapped"
        )
        for item in fixture.trackerCases {
            let resolved = AddonTrackerIdentityResolver.resolve(
                primary: item.primary ?? fallback, external: item.external,
                supportedNamespaces: Set(item.supported),
                isLive: item.name.lowercased().contains("live item")
            )
            if item.outcome.hasPrefix("deliver:") {
                guard case .deliver(let delivered) = resolved else {
                    Issue.record("Expected delivery for \(item.name)")
                    continue
                }
                #expect("deliver:\(delivered.namespace):\(delivered.type):\(delivered.id)" == item.outcome)
            } else {
                #expect(resolved == .skippedUnsupportedIdentity, "\(item.name)")
            }
        }
        for item in fixture.maturityCases {
            let gate = AddonContentPolicyGate(
                maximumAge: item.unknownRatings == "block" ? 12 : nil,
                unknownRatings: item.unknownRatings == "block" ? .block : .allow
            )
            #expect(gate.allows(identity: fallback, minimumAge: item.minimumAge) == (item.outcome == "allowed"))
        }
    }

    @Test("playback-sessions-v1 cutover fixture enforces 426 update required with localized copy")
    func playbackSessionCutoverVector() async throws {
        let data = try Data(contentsOf: Self.specVectorURL("playback-sessions-v1.json"))
        let fixture = try JSONDecoder().decode(PlaybackCutoverFixture.self, from: data)
        let refuseCase = try #require(
            fixture.cutoverCases.first { $0.client == "apple-tv" && $0.expected["decision"] == .string("refuse") }
        )
        let body = try JSONEncoder().encode(refuseCase.expected)
        let baseURL = try #require(URL(string: "https://hearth.example/den/cfg"))
        let mock = MockHTTPClient().on("/playback/sessions", .status(426, body: body))
        let client = HearthPlaybackClient(
            http: mock, baseURL: baseURL, product: .appleTV, interfaceLocale: "es-UY"
        )
        let source = try #require(HearthPlaybackSource(
            baseURL: baseURL, contentRef: "cref-1", sourceOptionID: "opt-1"
        ))
        do {
            _ = try await client.start(
                source: source, strategy: .automatic, continuityID: nil,
                delivery: .lan, requestID: "req-cutover"
            )
            Issue.record("Expected 426 update required")
        } catch HearthPlaybackClientError.updateRequired(let text) {
            #expect(text == "Actualiza Den para reproducir este título.")
        }
    }

    @Test("hearth-jobs-v1 target resolution vector decodes through HearthJobsClient")
    func jobsVector() async throws {
        let jobsData = try Data(contentsOf: Self.specVectorURL("hearth-jobs-v1.json"))
        let jobsFixture = try JSONDecoder().decode(JobsVectorFixture.self, from: jobsData)
        let resolvedBody = try JSONEncoder().encode(try #require(jobsFixture.targetJourney.expectedResults.first?.body))
        let snapshotJSON = #"""
        {"denJobs":{"version":1,"targetResolution":1,"minimumClientGeneration":1,"cutoverId":"cut_7Qm2","phase":"active"},
         "records":{"requests":[],"references":[],"jobs":[]},"targets":[]}
        """#
        let mockJobs = MockHTTPClient()
            .on("/jobs/targets/resolve", .ok(resolvedBody))
            .on("/jobs", .json(snapshotJSON))
        let jobsClient = HearthJobsClient(http: mockJobs)
        let manifest = try #require(URL(string: "https://hearth.example/den/cfg/manifest.json"))
        _ = try await jobsClient.read(manifests: [manifest], locale: "en-US")
        let resolved = try await jobsClient.resolve(
            .episode(MediaIdentifier(1399, .tv), season: 1, episode: 2),
            manifests: [manifest], locale: "en-US"
        )
        #expect(resolved.target.ref == "target_harbor_s1e2")
        #expect(resolved.descriptor.name == "Harbor Lights")
    }

    @Test("read-resources-v1 vectors decode through HearthReadClient")
    func readResourcesVector() async throws {
        let manifest = try #require(URL(string: "https://hearth.example/den/cfg/manifest.json"))
        let readData = try Data(contentsOf: Self.specVectorURL("read-resources-v1.json"))
        let readFixture = try JSONDecoder().decode(ReadResourcesFixture.self, from: readData)
        let addonsJSON = try JSONEncoder().encode(
            JSONValue.object(["addons": .array([readFixture.manifestCase.expected])])
        )
        let catalogExpected = try #require(readFixture.exchanges.first { $0.kind == "catalog" }?.expected)
        let metaExpected = try #require(readFixture.exchanges.first { $0.kind == "metadata" }?.expected)
        let mockRead = MockHTTPClient()
            .on("/read/addons", .ok(addonsJSON))
            .on("/read/catalog", .ok(try JSONEncoder().encode(catalogExpected)))
            .on("/read/metadata", .ok(try JSONEncoder().encode(metaExpected)))
        let context = HearthReadProjectionContext(
            interfaceLocale: "en-US", profileID: "owner",
            contentPolicy: .init(maximumAge: nil, unknownRatings: .allow, revision: "policy-7")
        )
        let readClient = HearthReadClient(
            http: mockRead, baseURL: manifest.deletingLastPathComponent(), product: .appleTV, context: context
        )
        let addons = try await readClient.addons()
        #expect(addons.first?.manifestID == "org.example.stock")
        let firstCatalog = try #require(addons.first?.catalogs.first)
        let items = try await readClient.catalog(
            authority: "addon:11111111111111111111111111111111",
            catalog: firstCatalog, arguments: ["country": .single("UY")]
        )
        #expect(items.first?.name == "Harbor Lights")
        let metadata = try await readClient.metadata(
            identity: AddonContentIdentity(
                namespace: "addon:11111111111111111111111111111111", type: "series", id: "stock:shared"
            )
        )
        #expect(metadata.behavior.isLive)
        #expect(metadata.behavior.defaultVideo?.id == "stock:shared:live")
        #expect(metadata.orderedVideos().first?.identity.id == "stock:shared:live")
    }
}
