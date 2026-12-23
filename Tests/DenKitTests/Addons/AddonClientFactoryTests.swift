import Foundation
import Testing
@testable import DenKit

/// Which add-on clients carry the profile's content policy. Only den-atlas can honour it, so a purpose that gains the
/// policy sends a Kid profile's limits to a third party, and one that loses it serves a Kid what Owner sees.
@Suite("Add-on client factory")
struct AddonClientFactoryTests {
    private let manifestURL = URL(string: "https://addon.example/cfg/manifest.json")!
    private let base = URL(string: "https://addon.example/cfg")!
    private let kid = AtlasPolicyScope(AtlasAccessPolicy(maximumAge: 7, unknownRatings: .block))

    private func manifest(capabilities: Set<String>) -> AddonManifest {
        AddonManifest(id: "com.example.addon", name: "Addon", version: "1", resources: ["catalog"],
                      types: ["movie"], capabilities: capabilities)
    }

    @Test("only atlas's index, search lanes, ranking and a dataset add-on's catalog carry the policy")
    func policyCarryingPurposes() throws {
        let clients = AddonClientFactory(http: MockHTTPClient(), policy: kid)
        let install = AddonRegistry.StreamInstallation(manifestURL: manifestURL, isHearthAuthority: true)
        let dataset = try #require(clients.catalog(manifest(capabilities: ["dataset"]), at: manifestURL))
        let carrying: [String: AddonClient] = [
            "index": clients.index(base: base),
            "searchIndex": clients.searchIndex(base: base),
            "ranking": clients.ranking(base: base),
            "catalog(dataset)": dataset,
        ]
        let plain: [String: AddonClient] = [
            "manifest": clients.manifest(manifestURL),
            "streams": clients.streams(install, interfaceLocale: "en-US"),
            "availability": clients.availability(manifestURL),
            "subtitles": clients.subtitles(manifestURL),
            "trailers": clients.trailers(base: base),
            "unfilteredCatalog": clients.unfilteredCatalog(manifestURL),
            "catalogSearch": clients.catalogSearch(manifestURL),
            "airing": clients.airing(base: base),
            "descriptor": clients.descriptor(base: base),
            "embed": clients.embed(base: base),
            "control": clients.control(manifestURL),
        ]
        for (purpose, client) in carrying {
            #expect(client.policyScope === kid, "\(purpose) must carry the policy")
        }
        for (purpose, client) in plain {
            #expect(client.policyScope == nil, "\(purpose) must ask unrestricted")
        }
    }

    @Test("a non-dataset catalog is left out under a restricted policy and asked plainly otherwise")
    func nonDatasetCatalog() throws {
        let other = manifest(capabilities: [])
        #expect(AddonClientFactory(http: MockHTTPClient(), policy: kid).catalog(other, at: manifestURL) == nil)
        let open = AddonClientFactory(http: MockHTTPClient(), policy: AtlasPolicyScope())
        let client = try #require(open.catalog(other, at: manifestURL))
        #expect(client.policyScope == nil)
    }

    @Test("each purpose goes over its own transport")
    func transportPerPurpose() async throws {
        let shared = MockHTTPClient().setFallback(.status(404))
        let streams = MockHTTPClient().setFallback(.status(404))
        var transports = AddonClientFactory.Transports(shared)
        transports.streams = streams
        let clients = AddonClientFactory(transports)
        _ = await clients.availability(manifestURL).health()
        _ = await clients.subtitles(manifestURL).health()
        #expect(streams.requestCount == 1)
        #expect(shared.requestCount == 1)
    }
}
