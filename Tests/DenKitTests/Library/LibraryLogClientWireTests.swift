import CryptoKit
import Foundation
import Testing
@testable import DenKit

struct LibraryLogClientWireTests {
    @Test("wire capability is per client so household is 5 and profile remains 4")
    func perClientWireVersion() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 0x11, count: 32)))
        let path = "/lib/\(keys.id)/changes"
        let response = #"{"entries":[],"head":0,"more":false,"generation":"g"}"#
        let householdHTTP = MockHTTPClient().on(path, .json(response))
        let profileHTTP = MockHTTPClient().on(path, .json(response))
        let base = URL(string: "https://edge.example")!

        _ = try await LibraryLogClient(http: householdHTTP, baseURL: base, keys: keys, wireVersion: 5)
            .changes(since: 0)
        _ = try await LibraryLogClient(http: profileHTTP, baseURL: base, keys: keys)
            .changes(since: 0)

        #expect(householdHTTP.lastRequest?.value(forHTTPHeaderField: "x-den-wire") == "5")
        #expect(profileHTTP.lastRequest?.value(forHTTPHeaderField: "x-den-wire") == "4")
    }

    @Test("changes rejects contradictory body and header generation evidence")
    func contradictoryGenerationEvidence() async throws {
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 0x22, count: 32)))
        let path = "/lib/\(keys.id)/changes"
        let base = URL(string: "https://edge.example")!
        let changed = #"{"entries":[],"head":0,"more":false,"generation":"body"}"#
        let present = MockHTTPClient().on(
            path,
            .json(changed).with(headers: ["x-den-generation": "header"])
        )
        let missing = MockHTTPClient().on(
            path,
            .json(#"{"generation":"body"}"#, status: 404)
                .with(headers: ["x-den-generation": "header"])
        )

        await #expect(throws: LibraryLogClient.LogError.unreachable("inconsistent library generation evidence")) {
            _ = try await LibraryLogClient(http: present, baseURL: base, keys: keys).changes(since: 0)
        }
        await #expect(throws: LibraryLogClient.LogError.unreachable("inconsistent library generation evidence")) {
            _ = try await LibraryLogClient(http: missing, baseURL: base, keys: keys).changes(since: 0)
        }
    }

    @Test("a contradictory page commits nothing and the next coherent pull converges")
    func contradictoryPageRetriesWithoutCommitting() async throws {
        try await withLibraryLogFixture(prefix: "contradictory-library-generation") { fixture in
            let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 0x23, count: 32)))
            let document = try LibraryDocument(body: [
                "format": .number(4), "kind": .string("title"),
                "title": .object(["type": .string("movie"), "id": .number(693_134)]),
                "status": .object([
                    "value": .string("watchlist"),
                    "at": .array([.number(1_789_000_000_000), .number(0), .string("web0000000000001")]),
                ]),
            ])
            let sealed = try LibraryWire.seal(.document(document), keys: keys)
            let stale = #"{"entries":[{"k":"\#(sealed.k)","seq":1,"v":"\#(sealed.v)"}],"head":1,"more":false,"generation":"stale"}"#
            let current = #"{"entries":[{"k":"\#(sealed.k)","seq":1,"v":"\#(sealed.v)"}],"head":1,"more":false,"generation":"current"}"#
            let path = "/lib/\(keys.id)/changes"
            let http = MockHTTPClient().onSequence(path, [
                .json(stale).with(headers: ["x-den-generation": "current"]),
                .json(current).with(headers: ["x-den-generation": "current"]),
            ])
            let store = InMemoryLibraryStore()
            let client = LibraryLogClient(http: http, baseURL: URL(string: "https://edge.example")!, keys: keys)
            let log = try fixture.log {
                try LibraryLog(store: store, client: client, keys: keys,
                               device: "aaaaaaaaaaaaaaaa", statePath: $0)
            }

            let rejected = await log.pullPass()
            #expect(rejected.changed == 0)
            #expect(!rejected.reachedHead)
            #expect(await log.head == 0)
            #expect(await log.generation == nil)
            #expect(await log.known.isEmpty)
            #expect(await store.item(MediaIdentifier(693_134, .movie)) == nil)

            let retry = try fixture.log {
                try LibraryLog(store: store, client: client, keys: keys,
                               device: "aaaaaaaaaaaaaaaa", statePath: $0)
            }
            #expect(await retry.head == 0, "the rejected head was not durable")
            #expect(await retry.generation == nil, "the rejected generation was not durable")
            #expect(await retry.known.isEmpty, "the rejected row was not durable")

            let retried = await retry.pullPass()
            #expect(retried.changed == 1)
            #expect(retried.reachedHead)
            #expect(await retry.head == 1)
            #expect(await retry.generation == "current")
            #expect(await retry.known[sealed.k]?.seq == 1)
            #expect(await store.item(MediaIdentifier(693_134, .movie))?.status.value == .watchlist)
            #expect(http.requestCount == 2)
        }
    }
}
