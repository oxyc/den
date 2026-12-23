import DenKit
@testable import DenLibraryClient
import Foundation
import Synchronization
import Testing

extension PairedLibrarySessionTests {
    @Test("Hearth durable jobs refresh on profile activation, isolate Kid profiles, and handle 426")
    func durableJobsProfileIsolationAndUpdateRequired() async throws {
        let edge = RuntimeEdge()
        let allowed = item(550, "Allowed Film")
        try injectProfiles(into: edge)
        let storedPIN = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(storedPIN)], into: edge)
        try injectApprovals([allowed.identifier], kid: kidID, into: edge)
        try injectSettings(
            name: "plugins",
            values: ["https://hearth.example/den/configured/manifest.json": .bool(true)],
            into: edge
        )
        let jobsServer = SessionJobsHTTP(status: 200, body: Data(Self.durableJobsSnapshot.utf8))
        let fixture = try await makeSession(edge: edge, jobsHTTP: jobsServer)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        await fixture.paired.start()
        #expect(await fixture.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        await fixture.paired.durableDownloadsRefreshTask?.value
        #expect(fixture.paired.jobDownloads.map(\.name) == ["Allowed Film", "Restricted Film", "Unmapped History"])

        // Switching to Kid automatically refreshes and filters out unpermitted and unmapped titles.
        let restrictedDownload = try #require(fixture.paired.jobDownloads.first { $0.referenceId == "ref-restricted" })
        #expect(await fixture.paired.selectProfile(kidID) == .activated)
        let kidLibrary = try #require(fixture.paired.library)
        await fixture.paired.durableDownloadsRefreshTask?.value
        #expect(fixture.paired.jobDownloads.map(\.name) == ["Allowed Film"])
        #expect(await fixture.paired.cancelDurableDownload(restrictedDownload, from: kidLibrary) == .unavailable)

        // HTTP 426 retires the active profile runtime cleanly.
        jobsServer.set(status: 426, body: Data(#"{"error":"client_update_required","minimumClientGeneration":2}"#.utf8))
        #expect(await fixture.paired.refreshDurableDownloads(from: kidLibrary) == .updateRequired(minimum: 2))
        #expect(fixture.paired.status == .updateRequired(minimum: 2))
        #expect(fixture.paired.library == nil)
        #expect(fixture.paired.jobDownloads.isEmpty)
    }

    @Test("relaunch while Hearth is unavailable stays ready without resurrecting retired legacy state")
    func relaunchOfflineKeepsSessionReady() async throws {
        let edge = RuntimeEdge()
        try injectProfiles(into: edge)
        let storedPIN = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 9, count: 16))
        try injectSettings(name: "keys", values: ["parentalPIN": .string(storedPIN)], into: edge)
        try injectSettings(
            name: "plugins",
            values: ["https://hearth.example/den/configured/manifest.json": .bool(true)],
            into: edge
        )
        let jobsServer = SessionJobsHTTP(status: 200, body: Data(Self.durableJobsSnapshot.utf8))
        let first = try await makeSession(edge: edge, jobsHTTP: jobsServer)
        defer { try? FileManager.default.removeItem(at: first.root) }

        await first.paired.start()
        #expect(await first.paired.selectProfile(ownerID, ownerPIN: "1234") == .activated)
        await first.paired.durableDownloadsRefreshTask?.value
        #expect(!first.paired.jobDownloads.isEmpty)
        first.paired.deactivate()

        // Relaunch against the same household directory while Hearth returns 503.
        jobsServer.set(status: 503, body: Data())
        let relaunched = try await makeSession(edge: edge, root: first.root, jobsHTTP: jobsServer)
        await relaunched.paired.start()
        #expect(relaunched.paired.status == .ready)
        #expect(relaunched.paired.activeProfile?.id == ownerID)
        let library = try #require(relaunched.paired.library)
        #expect(await relaunched.paired.refreshDurableDownloads(from: library) == .unavailable)
    }

    private static let durableJobsSnapshot = #"""
    {
      "denJobs":{"version":1,"targetResolution":1,"minimumClientGeneration":1,"cutoverId":"cut_ios","phase":"active"},
      "records":{
        "requests":[
          {"requestId":"req-allowed","kind":"film","target":{"kind":"film","ref":"t-550"},"status":"active","requestedAt":1796130000000},
          {"requestId":"req-restricted","kind":"film","target":{"kind":"film","ref":"t-553"},"status":"active","requestedAt":1796125000000},
          {"requestId":"req-unmapped","kind":"film","target":{"kind":"film","ref":"t-unmapped"},"status":"cancelled","requestedAt":1796120000000}
        ],
        "references":[
          {"referenceId":"ref-allowed","requestId":"req-allowed","jobId":"job-allowed","status":"active"},
          {"referenceId":"ref-restricted","requestId":"req-restricted","jobId":"job-restricted","status":"active"},
          {"referenceId":"ref-unmapped","requestId":"req-unmapped","jobId":"job-unmapped","status":"cancelled"}
        ],
        "jobs":[
          {
            "jobId":"job-allowed","target":{"kind":"film","ref":"t-550"},"state":"active",
            "attempt":1,"actions":["cancel"],"createdAt":1796130000000,"updatedAt":1796130000000
          },
          {
            "jobId":"job-restricted","target":{"kind":"film","ref":"t-553"},"state":"active",
            "attempt":1,"actions":["cancel"],"createdAt":1796125000000,"updatedAt":1796125000000
          },
          {
            "jobId":"job-unmapped","target":{"kind":"film","ref":"t-unmapped"},"state":"cancelled",
            "attempt":1,"actions":[],"createdAt":1796120000000,"updatedAt":1796120000000
          }
        ]
      },
      "targets":[
        {
          "target":{"kind":"film","ref":"t-550"},
          "content":{"namespace":"tmdb","type":"movie","id":"550"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"550"},"id":"movie"},
          "name":"Allowed Film","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t-553"},
          "content":{"namespace":"tmdb","type":"movie","id":"553"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"553"},"id":"movie"},
          "name":"Restricted Film","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t-unmapped"},
          "content":{"namespace":"addon:legacy","type":"movie","id":"old-1"},
          "name":"Unmapped History","displayLocale":"en-US"
        }
      ]
    }
    """#
}

private final class SessionJobsHTTP: HTTPClient, Sendable {
    private let state: Mutex<(status: Int, body: Data)>

    init(status: Int, body: Data) {
        state = Mutex((status, body))
    }

    func set(status: Int, body: Data) {
        state.withLock { $0 = (status, body) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let current = state.withLock { $0 }
        return (current.body, HTTPURLResponse(url: url, statusCode: current.status, httpVersion: nil, headerFields: nil)!)
    }
}
