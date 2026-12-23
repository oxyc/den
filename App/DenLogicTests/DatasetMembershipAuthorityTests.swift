import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Dataset membership authority")
struct DatasetMembershipAuthorityTests {
    private let series = TMDBID(259909)

    @Test("AddonStore replacement withdraws Atlas and airing before B publishes and fences late A work",
          .timeLimit(.minutes(1)))
    func replacementFencesDescriptorAndAiring() async throws {
        let http = DatasetAuthorityHTTP()
        let app = AppModel(
            environment: AppEnvironment(arguments: ["--uitesting"]),
            testingTransport: http
        )
        #expect(app.addonStore.onDatasetMembershipChange == nil,
                "a hosted/UI test run still installs no automatic network callback")

        // AppModel's UI-test shell intentionally uses the process-wide UI-test defaults suite. A simulator that
        // still has the pre-Keychain addon list there migrates it into this model's in-memory store during init;
        // start this authority fixture from its declared empty membership instead of making `add(A)` a no-op.
        app.addonStore.replaceAll([])

        let registry = AddonRegistry(http: http)
        let services = DatasetSelectionServices(
            descriptorHTTP: http,
            atlasHTTP: http,
            staleCaches: [],
            trustedKey: { _ in nil },
            removesLegacyDescriptor: false
        )
        app.observeDatasetMembershipChanges(addons: app.addonStore, registry: registry, services: services)

        app.addonStore.add(DatasetAuthorityHTTP.aManifest)
        #expect(await http.waitForDescriptor(host: DatasetAuthorityHTTP.aHost, count: 1))
        #expect(await waitUntil { app.recommendBase?.host == DatasetAuthorityHTTP.aHost && app.atlas != nil })
        #expect(app.featureIndex.airingProvider()?.baseURL.host == DatasetAuthorityHTTP.aHost)

        let heldAiring = Task { await app.airing.lookups(for: [AiringRef(tmdb: series)]) }
        #expect(await http.waitForAiring(host: DatasetAuthorityHTTP.aHost, count: 1))

        // A launch/config refresh uses this same production selector. Hold its second A descriptor so the
        // membership replacement must fence both an old descriptor publisher and an old airing publisher.
        app.startFeatureIndexLoad(addons: app.addonStore, registry: registry, services: services)
        #expect(await http.waitForDescriptor(host: DatasetAuthorityHTTP.aHost, count: 2))

        app.addonStore.replaceAll([DatasetAuthorityHTTP.bManifest])
        #expect(await http.waitForDescriptor(host: DatasetAuthorityHTTP.bHost, count: 1))
        #expect(app.recommendBase == nil)
        #expect(app.atlas == nil)
        #expect(app.featureIndex.airingProvider() == nil)
        #expect(await app.airing.lookups(for: [AiringRef(tmdb: series)])[series] == .retryableUnknown)
        #expect(await http.airingCount(host: DatasetAuthorityHTTP.aHost) == 1)
        #expect(await http.airingCount(host: DatasetAuthorityHTTP.bHost) == 0)

        await http.releaseBDescriptor()
        #expect(await waitUntil { app.recommendBase?.host == DatasetAuthorityHTTP.bHost && app.atlas != nil })
        let atlasB = try #require(app.atlas)
        #expect(app.featureIndex.airingProvider()?.baseURL.host == DatasetAuthorityHTTP.bHost)
        #expect(await app.airing.airing(for: series)?.service == "B")

        await http.releaseADescriptor()
        await http.releaseAAiring()
        #expect(await heldAiring.value[series] == .retryableUnknown)
        for _ in 0..<20 { await Task.yield() }

        #expect(app.recommendBase?.host == DatasetAuthorityHTTP.bHost)
        #expect(app.atlas === atlasB)
        #expect(app.featureIndex.airingProvider()?.baseURL.host == DatasetAuthorityHTTP.bHost)
        #expect(await app.airing.airing(for: series)?.service == "B")
        #expect(await http.descriptorCount(host: DatasetAuthorityHTTP.aHost) == 2)
        #expect(await http.descriptorCount(host: DatasetAuthorityHTTP.bHost) == 1)
        #expect(await http.airingCount(host: DatasetAuthorityHTTP.aHost) == 1)
        #expect(await http.airingCount(host: DatasetAuthorityHTTP.bHost) == 1)
    }

    @Test("an add-on change clears the dead-release marks; a reordered list keeps them")
    func addonChangeClearsDeadMarks() {
        let app = AppModel(environment: AppEnvironment(arguments: ["--uitesting"]),
                           testingTransport: DatasetAuthorityHTTP())
        app.addonStore.replaceAll([])
        let dead = URL(string: "https://media.example/dead.mkv")!
        let content = DeadStreamStore.contentKey(MediaIdentifier(1, .movie))
        app.deadStreams.markDead(dead, content: content)
        app.addonStore.add(DatasetAuthorityHTTP.aManifest)
        #expect(!app.deadStreams.isDead(dead, content: content), "a mark made under the old add-ons is gone")

        app.addonStore.add(DatasetAuthorityHTTP.bManifest)
        app.deadStreams.markDead(dead, content: content)
        app.addonStore.replaceAll([DatasetAuthorityHTTP.bManifest, DatasetAuthorityHTTP.aManifest])
        #expect(app.deadStreams.isDead(dead, content: content), "the same add-ons in another order")
        app.addonStore.remove(DatasetAuthorityHTTP.aManifest)
        #expect(!app.deadStreams.isDead(dead, content: content))
    }

    /// Waits for the model's observed state to satisfy `condition`. Ends with the condition's value when the test is
    /// cancelled (its time limit), so a state that never arrives fails the expectation instead of hanging.
    private func waitUntil(_ condition: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        for await met in Observations(condition) where met { return true }
        return condition()
    }
}

private actor DatasetAuthorityHTTP: HTTPClient {
    static let aHost = "tv-atlas-a.example"
    static let bHost = "tv-atlas-b.example"
    static let aManifest = URL(string: "https://\(aHost)/manifest.json")!
    static let bManifest = URL(string: "https://\(bHost)/manifest.json")!

    private var descriptorCounts: [String: Int] = [:]
    private var airingCounts: [String: Int] = [:]
    private var heldADescriptor: CheckedContinuation<Void, Never>?
    private var heldBDescriptor: CheckedContinuation<Void, Never>?
    private var heldAAiring: CheckedContinuation<Void, Never>?

    func descriptorCount(host: String) -> Int { descriptorCounts[host, default: 0] }
    func airingCount(host: String) -> Int { airingCounts[host, default: 0] }

    private enum Request { case descriptor, airing }
    private struct Waiter {
        let id: UUID
        let request: Request
        let host: String
        let count: Int
        let continuation: CheckedContinuation<Bool, Never>
    }
    /// Resumed by the request that reaches their count, not polled: a polling loop on this actor competes with the
    /// detached production loader for the same actor that must record the request.
    private var waiters: [Waiter] = []

    func waitForDescriptor(host: String, count: Int) async -> Bool {
        await wait(for: .descriptor, host: host, count: count)
    }

    func waitForAiring(host: String, count: Int) async -> Bool {
        await wait(for: .airing, host: host, count: count)
    }

    private func count(of request: Request, host: String) -> Int {
        switch request {
        case .descriptor: descriptorCounts[host, default: 0]
        case .airing: airingCounts[host, default: 0]
        }
    }

    /// True once `count` such requests reached `host`; false if the test is cancelled (its time limit) first.
    private func wait(for request: Request, host: String, count: Int) async -> Bool {
        if self.count(of: request, host: host) >= count { return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: false) }
                waiters.append(Waiter(id: id, request: request, host: host, count: count, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    private func record(_ request: Request, host: String) -> Int {
        switch request {
        case .descriptor: descriptorCounts[host, default: 0] += 1
        case .airing: airingCounts[host, default: 0] += 1
        }
        let reached = count(of: request, host: host)
        let met = waiters.filter { $0.request == request && $0.host == host && $0.count <= reached }
        waiters.removeAll { $0.request == request && $0.host == host && $0.count <= reached }
        for waiter in met { waiter.continuation.resume(returning: true) }
        return reached
    }

    func releaseADescriptor() { heldADescriptor?.resume(); heldADescriptor = nil }
    func releaseBDescriptor() { heldBDescriptor?.resume(); heldBDescriptor = nil }
    func releaseAAiring() { heldAAiring?.resume(); heldAAiring = nil }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let host = url.host ?? ""
        switch url.path {
        case "/manifest.json":
            let id = host == Self.aHost ? "org.den.tv-atlas-a" : "org.den.tv-atlas-b"
            return response(
                url,
                body: #"{"id":"\#(id)","name":"Atlas","version":"1","resources":["dataset"],"types":["series"]}"#
            )
        case "/dataset.json":
            let count = record(.descriptor, host: host)
            if host == Self.aHost, count == 2 {
                await withCheckedContinuation { heldADescriptor = $0 }
            } else if host == Self.bHost, count == 1 {
                await withCheckedContinuation { heldBDescriptor = $0 }
            }
            return response(
                url,
                body: #"{"datasetVersion":"v1","taxonomyVersion":"t1","embed":true,"queries":true}"#
            )
        case let path where path.hasPrefix("/airing/tv/"):
            if record(.airing, host: host) == 1, host == Self.aHost {
                await withCheckedContinuation { heldAAiring = $0 }
            }
            let service = host == Self.aHost ? "A" : "B"
            return response(
                url,
                body: #"{"source":"tvmaze","status":"running","service":"\#(service)","previous":{"season":2,"episode":1,"date":"2026-11-01"},"upcoming":[]}"#,
                headers: ["Cache-Control": "public, max-age=777600"]
            )
        case "/index/taxonomy.json":
            return response(url, body: #"{"subgenres":[],"moods":[],"taxonomyVersion":"t1"}"#)
        default:
            return response(url, status: 404, body: #"{"error":"not_found"}"#)
        }
    }

    private func response(_ url: URL, status: Int = 200, body: String,
                          headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"].merging(headers) { $1 }
        )!)
    }
}
