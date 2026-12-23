import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("Hearth durable jobs client")
struct HearthJobsClientTests {
    private let manifest = URL(string: "https://hearth.example/den/configured/manifest.json")!

    @Test("active read sends the native generation and keeps converted history display-safe")
    func activeProjection() async throws {
        let body = Self.snapshot
        let http = MockHTTPClient().on("/den/configured/jobs", .json(body))
        let client = HearthJobsClient(http: http)

        let snapshot = try await client.read(manifests: [manifest], locale: "en-US")

        #expect(snapshot.downloads.map(\.state) == [.wanted, .completed, .cancelled])
        #expect(snapshot.downloads.map(\.name) == ["Rebecka Martinsson", "Film Done", "Unavailable title"])
        #expect(snapshot.downloads[0].mediaIdentifier == MediaIdentifier(1399, .tv))
        #expect(snapshot.downloads[0].requestKind == "season")
        #expect(snapshot.downloads[0].group?.id == "season:2")
        let request = try #require(http.lastRequest)
        #expect(request.value(forHTTPHeaderField: "x-den-client") == "native")
        #expect(request.value(forHTTPHeaderField: "x-den-client-generation") == "1")
        #expect(request.value(forHTTPHeaderField: "x-den-interface-locale") == "en-US")
        for forbidden in ["provider", "release", "cache", "torrent", "debrid", "receipt", "contentRef"] {
            #expect(!body.contains(forbidden))
        }
    }

    @Test("neutral target request never contains a client target or presentation")
    func targetIdentityOnly() throws {
        let request = HearthJobsClient.TargetRequest.episode(
            MediaIdentifier(1399, .tv), season: 2, episode: 1
        )
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(Set(object.keys) == ["kind", "content", "video"])
        #expect(object["target"] == nil)
        #expect(object["name"] == nil)
        let video = try #require(object["video"] as? [String: Any])
        #expect(video["id"] as? String == "episode:2:1")
    }

    @Test("legacy leaves the old queue authoritative and a higher generation fences this client")
    func phaseAndGenerationGate() async {
        let legacy = HearthJobsClient(http: MockHTTPClient().setFallback(.status(404)))
        await #expect(throws: HearthJobsClient.Failure.legacy) {
            try await legacy.read(manifests: [manifest], locale: "en-US")
        }

        let update = HearthJobsClient(http: MockHTTPClient().setFallback(.json(
            #"{"error":"client_update_required","minimumClientGeneration":2}"#, status: 426
        )))
        await #expect(throws: HearthJobsClient.Failure.updateRequired(minimum: 2)) {
            try await update.read(manifests: [manifest], locale: "en-US")
        }

        let bareUpdate = HearthJobsClient(http: MockHTTPClient().setFallback(.status(426)))
        await #expect(throws: HearthJobsClient.Failure.updateRequired(minimum: nil)) {
            try await bareUpdate.read(manifests: [manifest], locale: "en-US")
        }

        let freezing = HearthJobsClient(http: MockHTTPClient().setFallback(.json(
            #"{"error":"jobs_cutover_in_progress"}"#, status: 503
        )))
        await #expect(throws: HearthJobsClient.Failure.cutoverInProgress) {
            try await freezing.read(manifests: [manifest], locale: "en-US")
        }

        let tooNew = Self.snapshot.replacingOccurrences(
            of: #""minimumClientGeneration":1"#, with: #""minimumClientGeneration":2"#
        )
        let higherGen = HearthJobsClient(http: MockHTTPClient().on("/den/configured/jobs", .json(tooNew)))
        await #expect(throws: HearthJobsClient.Failure.updateRequired(minimum: 2)) {
            try await higherGen.read(manifests: [manifest], locale: "en-US")
        }
    }

    @Test("percent-encoded config segments stay intact and legacy manifests do not block later active ones")
    func encodedConfigAndMultiManifest() async throws {
        let legacyManifest = URL(string: "https://old.example/den/oldcfg/manifest.json")!
        let encodedManifest = URL(string: "https://hearth.example/den/sealed%2Fcfg/manifest.json")!
        let http = PathCheckingJobsHTTP(routes: [
            "/den/oldcfg/jobs": (200, Data(Self.legacySnapshot.utf8)),
            "/den/sealed%2Fcfg/jobs": (200, Data(Self.snapshot.utf8)),
        ])
        let client = HearthJobsClient(http: http)

        let snapshot = try await client.read(manifests: [legacyManifest, encodedManifest], locale: "en-US")
        #expect(snapshot.downloads.count == 3)
        #expect(http.requestedEncodedPaths == ["/den/oldcfg/jobs", "/den/sealed%2Fcfg/jobs"])
    }

    @Test("command recovery checks the stored command receipt before replaying the exact command id")
    func commandIdempotencyRecovery() async throws {
        let http = CommandRecoveryJobsHTTP(snapshot: Self.snapshot, commandLookupStatus: 200)
        let client = HearthJobsClient(http: http)
        let resolution = try await client.resolve(.film(MediaIdentifier(550, .movie)), manifests: [manifest], locale: "en-US")
        let receipt = try await client.start(resolution, manifests: [manifest], locale: "en-US")

        #expect(receipt.requestId == "req-recovered")
        #expect(http.postCommandIDs.count == 1)
        #expect(http.lookedUpCommandIDs == http.postCommandIDs)

        let replayHTTP = CommandRecoveryJobsHTTP(snapshot: Self.snapshot, commandLookupStatus: 404)
        let replayClient = HearthJobsClient(http: replayHTTP)
        let replayResolution = try await replayClient.resolve(
            .film(MediaIdentifier(550, .movie)), manifests: [manifest], locale: "en-US"
        )
        let replayReceipt = try await replayClient.start(replayResolution, manifests: [manifest], locale: "en-US")

        #expect(replayReceipt.requestId == "req-replayed")
        #expect(replayHTTP.postCommandIDs.count == 2)
        #expect(replayHTTP.postCommandIDs[0] == replayHTTP.postCommandIDs[1])
    }

    @Test("upgrade fixture is the exact library-v4 queue shape used by conversion")
    func preCutoverFixture() throws {
        let object = try #require(JSONSerialization.jsonObject(
            with: Fixtures.data("hearth-jobs/pre-cutover-library-v4.json")
        ) as? [String: Any])
        let lease = try #require(object["lease"] as? [String: Any])
        let rows = try #require(object["rows"] as? [[String: Any]])
        #expect(lease["name"] as? String == "download-lease")
        #expect(Set(rows.compactMap { $0["name"] as? String }) == [
            "download:movie:550:-1:-1", "download:tv:1399:2:2",
            "download:movie:553:-1:-1", "download:movie:552:-1:-1",
        ])
    }

    private static let snapshot = #"""
    {
      "denJobs":{"version":1,"targetResolution":1,"minimumClientGeneration":1,"cutoverId":"cut_7Qm2","phase":"active"},
      "records":{
        "requests":[
          {"requestId":"req-wanted","kind":"season","target":{"kind":"season","ref":"opaque-season"},"status":"active","requestedAt":1796130000000},
          {"requestId":"req-done","kind":"film","target":{"kind":"film","ref":"opaque-done"},"status":"completed","requestedAt":1796125000000},
          {"requestId":"req-cancelled","kind":"film","target":{"kind":"film","ref":"opaque-cancelled"},"status":"cancelled","requestedAt":1796120000000}
        ],
        "references":[
          {"referenceId":"ref-wanted","requestId":"req-wanted","jobId":"job-wanted","status":"active"},
          {"referenceId":"ref-done","requestId":"req-done","jobId":"job-done","status":"completed"},
          {"referenceId":"ref-cancelled","requestId":"req-cancelled","jobId":"job-cancelled","status":"cancelled"}
        ],
        "jobs":[
          {
            "jobId":"job-wanted","target":{"kind":"episode","ref":"opaque-wanted"},"state":"wanted",
            "attempt":1,"actions":["cancel"],"createdAt":1796130000000,"updatedAt":1796130000000
          },
          {
            "jobId":"job-done","target":{"kind":"film","ref":"opaque-done"},"state":"completed",
            "attempt":1,"actions":[],"createdAt":1796125000000,"updatedAt":1796125300000
          },
          {
            "jobId":"job-cancelled","target":{"kind":"film","ref":"opaque-cancelled"},"state":"cancelled",
            "attempt":1,"actions":[],"createdAt":1796120000000,"updatedAt":1796120000000
          }
        ]
      },
      "targets":[
        {
          "target":{"kind":"season","ref":"opaque-season"},
          "content":{"namespace":"tmdb","type":"tv","id":"1399"},
          "group":{"content":{"namespace":"tmdb","type":"tv","id":"1399"},"id":"season:2"},
          "name":"Rebecka Martinsson","season":2,"displayLocale":"en-US"
        },
        {
          "target":{"kind":"episode","ref":"opaque-wanted"},
          "content":{"namespace":"tmdb","type":"tv","id":"1399"},
          "video":{"content":{"namespace":"tmdb","type":"tv","id":"1399"},"id":"episode:2:2"},
          "name":"Rebecka Martinsson","videoTitle":"Episode 2","season":2,"episode":2,"displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"opaque-done"},
          "content":{"namespace":"tmdb","type":"movie","id":"553"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"553"},"id":"movie"},
          "name":"Film Done","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"opaque-cancelled"},
          "content":{"namespace":"tmdb","type":"movie","id":"552"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"552"},"id":"movie"},
          "name":"Unavailable title","displayLocale":"en-US"
        }
      ]
    }
    """#

    private static let legacySnapshot = #"""
    {"denJobs":{"version":1,"targetResolution":1,"minimumClientGeneration":1,"phase":"legacy"},
     "records":{"requests":[],"references":[],"jobs":[]},"targets":[]}
    """#
}

private final class PathCheckingJobsHTTP: HTTPClient, Sendable {
    let routes: [String: (Int, Data)]
    private let paths = Mutex<[String]>([])

    init(routes: [String: (Int, Data)]) { self.routes = routes }
    var requestedEncodedPaths: [String] { paths.withLock { $0 } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        paths.withLock { $0.append(encoded) }
        let (status, body) = routes[encoded] ?? (404, Data())
        return (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private final class CommandRecoveryJobsHTTP: HTTPClient, Sendable {
    private let snapshot: String
    private let commandLookupStatus: Int
    private let state = Mutex<(posts: [String], lookups: [String])>(([], []))

    init(snapshot: String, commandLookupStatus: Int) {
        self.snapshot = snapshot
        self.commandLookupStatus = commandLookupStatus
    }

    var postCommandIDs: [String] { state.withLock(\.posts) }
    var lookedUpCommandIDs: [String] { state.withLock(\.lookups) }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let method = request.httpMethod ?? "GET"
        if method == "GET", url.path.hasSuffix("/jobs") {
            return (Data(snapshot.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if method == "POST", url.path.hasSuffix("/jobs/targets/resolve") {
            let body = #"""
            {"target":{"kind":"film","ref":"opaque-550"},
             "descriptor":{"target":{"kind":"film","ref":"opaque-550"},
               "content":{"namespace":"tmdb","type":"movie","id":"550"},
               "video":{"content":{"namespace":"tmdb","type":"movie","id":"550"},"id":"movie"},
               "name":"Film Q","displayLocale":"en-US"}}
            """#
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if method == "POST", url.path.hasSuffix("/jobs") {
            let payload = try #require(request.httpBody)
            let obj = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            let commandId = try #require(obj["commandId"] as? String)
            let attempt = state.withLock { current -> Int in
                current.posts.append(commandId)
                return current.posts.count
            }
            if attempt == 1 { throw URLError(.networkConnectionLost) }
            let receipt = #"{"commandId":"\#(commandId)","requestId":"req-replayed"}"#
            return (Data(receipt.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if method == "GET", url.path.contains("/jobs/commands/") {
            let commandId = url.lastPathComponent
            state.withLock { $0.lookups.append(commandId) }
            if commandLookupStatus == 200 {
                let receipt = #"{"commandId":"\#(commandId)","requestId":"req-recovered"}"#
                return (Data(receipt.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return (Data(), HTTPURLResponse(url: url, statusCode: commandLookupStatus, httpVersion: nil, headerFields: nil)!)
        }
        return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
    }
}
