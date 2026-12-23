@testable import Den
import DenKit
import Foundation
import Synchronization
import Testing

@MainActor
@Suite("Download queue durable Hearth jobs")
struct DownloadQueueDurableJobsTests {
    private let manifest = URL(string: "https://hearth.example/den/configured/manifest.json")!

    @Test("reconciles active Hearth job snapshots without announcing historical completions")
    func activeSnapshotReconcilesAndPreservesHistory() async throws {
        let queue = DownloadQueue()
        let http = MutableJobsHTTP(status: 200, body: Data(Self.activeSnapshot.utf8))
        queue.jobs = HearthJobsClient(http: http)
        queue.jobManifests = { [manifest] }
        queue.startPolling()

        for _ in 0..<50 where !queue.hasReconciledDurableSnapshot {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(queue.hasReconciledDurableSnapshot)
        #expect(queue.entries.map(\.title) == ["Rebecka Martinsson", "Film Q", "Film Done", "Unavailable title"])
        #expect(queue.status("ref-active").state == .fetching)
        #expect(queue.status("ref-wanted").state == .noWorkingRelease)
        #expect(queue.status("ref-done").state == .ready)
        #expect(queue.status("ref-cancelled").state == .cancelled)
        #expect(queue.announcement == nil, "cold launch must not announce historical completed downloads")

        queue.setPlayerShown(true)
        #expect(queue.jobObserver == nil, "player presentation pauses foreground observation")
        queue.setPlayerShown(false)
        #expect(queue.jobObserver != nil, "closing player resumes foreground observation")
        queue.stopPolling()
    }

    @Test("reopen reconciles without re-announcing history while live completion announces once")
    func liveCompletionAnnouncesOnce() async {
        let queue = DownloadQueue()
        let server = MutableJobsHTTP(status: 200, body: Data(Self.activeSnapshot.utf8))
        queue.jobs = HearthJobsClient(http: server)
        queue.jobManifests = { [manifest] }

        #expect(await queue.refreshDurableJobs() == .active)
        #expect(queue.announcement == nil)

        // Second identical refresh keeps the same references and still does not announce.
        #expect(await queue.refreshDurableJobs() == .active)
        #expect(queue.entries.map(\.id) == ["ref-wanted", "ref-active", "ref-done", "ref-cancelled"])
        #expect(queue.announcement == nil)

        // Active item finishes live -> announces once.
        server.set(status: 200, body: Data(Self.completedSnapshot.utf8))
        #expect(await queue.refreshDurableJobs() == .active)
        #expect(queue.announcement == "Film Q is ready to play.")
    }

    @Test("durable Hearth entries suppress invalid non-TMDB navigation and carry structured byte progress")
    func durableEntryPresentation() async {
        let queue = DownloadQueue()
        queue.jobs = HearthJobsClient(http: MutableJobsHTTP(status: 200, body: Data(Self.activeSnapshot.utf8)))
        queue.jobManifests = { [manifest] }
        #expect(await queue.refreshDurableJobs() == .active)

        let active = queue.entries.first { $0.id == "ref-active" }!
        let facts = DownloadQueue.facts(active, status: queue.status(active.id))
        #expect(facts.count == 1)

        let unmapped = queue.entries.first { $0.id == "ref-cancelled" }!
        #expect(unmapped.identifier == nil)

        #expect(DownloadQueue.State.unreachable.durableStartNotice != nil)
        #expect(DownloadQueue.State.notStarted.durableStartNotice != nil)
    }

    @Test("HTTP 426 latches update-required even when minimumClientGeneration is omitted")
    func updateRequiredLatchesHardGate() async {
        let queue = DownloadQueue()
        let server = MutableJobsHTTP(status: 200, body: Data(Self.activeSnapshot.utf8))
        queue.jobs = HearthJobsClient(http: server)
        queue.jobManifests = { [manifest] }
        #expect(await queue.refreshDurableJobs() == .active)

        server.set(status: 426, body: Data())
        await queue.cancelDurable("ref-active")
        #expect(queue.jobsUpdateRequired == HearthJobsClient.nativeGeneration + 1)

        // Remote config returning .none must not clear Router's hard update gate while Hearth 426 is active.
        let router = Router()
        router.setHardUpdateRequired(true)
        var reopened = false
        let admission = ConfigRefreshAdmission(
            config: ConfigModel(currentVersion: SemanticVersion(1, 0, 0), fetcher: { .permissiveDefault }),
            router: router,
            additionalHardRequired: { queue.jobsUpdateRequired != nil }
        )
        admission.apply(.none, onHard: {}, onAllowed: { reopened = true })
        #expect(!reopened)
        #expect(!router.contentAllowed)
    }

    private static let activeSnapshot = #"""
    {
      "denJobs":{"version":1,"targetResolution":1,"minimumClientGeneration":1,"cutoverId":"cut_1","phase":"active"},
      "records":{
        "requests":[
          {"requestId":"req-wanted","kind":"season","target":{"kind":"season","ref":"t-season"},"status":"active","requestedAt":1796130000000},
          {"requestId":"req-active","kind":"film","target":{"kind":"film","ref":"t-active"},"status":"active","requestedAt":1796128000000},
          {"requestId":"req-done","kind":"film","target":{"kind":"film","ref":"t-done"},"status":"completed","requestedAt":1796125000000},
          {"requestId":"req-cancelled","kind":"film","target":{"kind":"film","ref":"t-cancelled"},"status":"cancelled","requestedAt":1796120000000}
        ],
        "references":[
          {"referenceId":"ref-wanted","requestId":"req-wanted","jobId":"job-wanted","status":"active"},
          {"referenceId":"ref-active","requestId":"req-active","jobId":"job-active","status":"active"},
          {"referenceId":"ref-done","requestId":"req-done","jobId":"job-done","status":"completed"},
          {"referenceId":"ref-cancelled","requestId":"req-cancelled","jobId":"job-cancelled","status":"cancelled"}
        ],
        "jobs":[
          {
            "jobId":"job-wanted","target":{"kind":"episode","ref":"t-ep"},"state":"wanted",
            "attempt":1,"actions":["cancel"],"createdAt":1796130000000,"updatedAt":1796130000000
          },
          {
            "jobId":"job-active","target":{"kind":"film","ref":"t-active"},"state":"active",
            "attempt":1,"progress":{"completedBytes":500,"totalBytes":1000},
            "actions":["cancel"],"createdAt":1796128000000,"updatedAt":1796128500000
          },
          {
            "jobId":"job-done","target":{"kind":"film","ref":"t-done"},"state":"completed",
            "attempt":1,"actions":[],"createdAt":1796125000000,"updatedAt":1796125300000
          },
          {
            "jobId":"job-cancelled","target":{"kind":"film","ref":"t-cancelled"},"state":"cancelled",
            "attempt":1,"actions":[],"createdAt":1796120000000,"updatedAt":1796120000000
          }
        ]
      },
      "targets":[
        {
          "target":{"kind":"season","ref":"t-season"},
          "content":{"namespace":"tmdb","type":"tv","id":"1399"},
          "group":{"content":{"namespace":"tmdb","type":"tv","id":"1399"},"id":"season:2"},
          "name":"Rebecka Martinsson","season":2,"displayLocale":"en-US"
        },
        {
          "target":{"kind":"episode","ref":"t-ep"},
          "content":{"namespace":"tmdb","type":"tv","id":"1399"},
          "video":{"content":{"namespace":"tmdb","type":"tv","id":"1399"},"id":"episode:2:2"},
          "name":"Rebecka Martinsson","season":2,"episode":2,"displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t-active"},
          "content":{"namespace":"tmdb","type":"movie","id":"550"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"550"},"id":"movie"},
          "name":"Film Q","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t-done"},
          "content":{"namespace":"tmdb","type":"movie","id":"553"},
          "video":{"content":{"namespace":"tmdb","type":"movie","id":"553"},"id":"movie"},
          "name":"Film Done","displayLocale":"en-US"
        },
        {
          "target":{"kind":"film","ref":"t-cancelled"},
          "content":{"namespace":"addon:legacy","type":"movie","id":"legacy-552"},
          "name":"Unavailable title","displayLocale":"en-US"
        }
      ]
    }
    """#

    private static let completedSnapshot = activeSnapshot
        .replacingOccurrences(of: #""referenceId":"ref-active","requestId":"req-active","jobId":"job-active","status":"active""#,
                              with: #""referenceId":"ref-active","requestId":"req-active","jobId":"job-active","status":"completed""#)
        .replacingOccurrences(of: #""jobId":"job-active","target":{"kind":"film","ref":"t-active"},"state":"active""#,
                              with: #""jobId":"job-active","target":{"kind":"film","ref":"t-active"},"state":"completed""#)
}

private final class MutableJobsHTTP: HTTPClient, Sendable {
    private let current: Mutex<(status: Int, body: Data)>

    init(status: Int, body: Data) {
        current = Mutex((status, body))
    }

    func set(status: Int, body: Data) {
        current.withLock { $0 = (status, body) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let response = current.withLock { $0 }
        return (response.body, HTTPURLResponse(url: url, statusCode: response.status, httpVersion: nil, headerFields: nil)!)
    }
}
