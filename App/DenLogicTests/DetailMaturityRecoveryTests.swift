import DenKit
import Foundation
import Testing
@testable import Den

/// #859 — Detail shows where each official rating came from, and a failed classification lookup is a
/// recoverable notice with one Retry rather than an empty answer.
@MainActor
@Suite("DetailModel maturity provenance and recovery (#859)")
struct DetailMaturityRecoveryTests {
    private let id = MediaIdentifier(1, .movie)
    private static let answer = #"""
    {"minimumAge":21,"maturityRatings":[
      {"authority":"KAVI","authorityId":"kavi","rating":"K-16","normalizedAge":16}],
     "runtimeMaturityRatings":[
      {"authority":"IMDA","authorityId":"imda","jurisdiction":"sg","rating":"R21","normalizedAge":21,
       "warnings":[],"sourceUrl":"https://example.invalid","fetchedAt":1}]}
    """#

    private func model(_ server: ScriptedTitleServer, atlas: AtlasIndex? = nil) -> DetailModel {
        let atlas = atlas ?? AtlasIndex(httpClient: server, baseURL: URL(string: "https://atlas.example")!)
        return DetailModel(id: id, discovery: MockDiscovery(), index: { IndexAccess(atlas: atlas) })
    }

    @Test("runtime provider labels are shown after the published ones with their jurisdiction")
    func runtimeProvenance() async {
        let model = model(ScriptedTitleServer([.ok(Self.answer)]))
        await model.load()

        #expect(model.maturityRatings.map(\.rating) == ["K-16", "R21"])
        #expect(!model.maturityLookupFailed)
        #expect(MaturityProvenance.line(model.maturityRatings, minutes: { "\($0) min" })
            == "KAVI K-16  ·  IMDA R21 (SG)")
    }

    @Test("a failed lookup is a notice, Retry recovers it once, and nothing was published meanwhile")
    func failureThenRetry() async {
        let server = ScriptedTitleServer([.status(503), .ok(Self.answer)])
        let model = model(server)
        await model.load()
        #expect(model.maturityLookupFailed && model.maturityRatings.isEmpty)

        await model.retryMaturity()

        #expect(!model.maturityLookupFailed && !model.maturityLookupBusy)
        #expect(model.maturityRatings.map(\.rating) == ["K-16", "R21"])
        #expect(server.requests == 2)
    }

    @Test("an old Atlas without the title route is quiet absence, not a failure")
    func unsupportedIsQuiet() async {
        let model = model(ScriptedTitleServer([.status(404)]))
        await model.load()
        #expect(!model.maturityLookupFailed && model.maturityRatings.isEmpty)
    }

    @Test("a failed Retry keeps the notice and a duplicate activation does not start another request")
    func retryCoalesces() async {
        let server = ScriptedTitleServer([.status(503), .hold(.ok(Self.answer))])
        let model = model(server)
        await model.load()
        let first = Task { await model.retryMaturity() }
        while !server.isHolding { await Task.yield() }
        #expect(model.maturityLookupFailed && model.maturityLookupBusy)
        await model.retryMaturity()
        #expect(server.requests == 2)
        server.release()
        await first.value
        #expect(!model.maturityLookupFailed)
    }

    @Test("a late answer from a replaced Atlas cannot publish under the replacement")
    func atlasReplacement() async {
        let oldServer = ScriptedTitleServer([.hold(.ok(Self.answer))])
        let replacement = ScriptedTitleServer([.status(503)])
        let box = AtlasBox(AtlasIndex(httpClient: oldServer, baseURL: URL(string: "https://atlas.example")!))
        let model = DetailModel(id: id, discovery: MockDiscovery(), index: { IndexAccess(atlas: box.value) })
        let load = Task { await model.load() }
        while !oldServer.isHolding { await Task.yield() }
        box.value = AtlasIndex(httpClient: replacement, baseURL: URL(string: "https://atlas.example")!)
        oldServer.release()
        await load.value

        #expect(model.maturityRatings.isEmpty, "the old Atlas's labels never appear under the new one")
    }

    private final class AtlasBox: @unchecked Sendable {
        var value: AtlasIndex
        init(_ value: AtlasIndex) { self.value = value }
    }

    /// Answers `/index/title/movie/1.json` from a script, one entry per request; every other route is a 404.
    private final class ScriptedTitleServer: HTTPClient, @unchecked Sendable {
        enum Step {
            case ok(String), status(Int)
            indirect case hold(Step)
        }
        private let lock = NSLock()
        private var script: [Step]
        private var count = 0
        private var gate: CheckedContinuation<Void, Never>?
        private var holding = false
        init(_ script: [Step]) { self.script = script }
        var requests: Int { lock.withLock { count } }
        var isHolding: Bool { lock.withLock { holding } }
        func release() {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                defer { gate = nil; holding = false }
                return gate
            }
            waiting?.resume()
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            try await boundedData(for: request, maxBytes: .max)
        }

        func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            func reply(_ code: Int, _ body: String) -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
            }
            guard url.path == "/index/title/movie/1.json" else { return reply(404, "{}") }
            var step = lock.withLock { () -> Step in
                count += 1
                return script.isEmpty ? .status(404) : script.removeFirst()
            }
            if case .hold(let inner) = step {
                await withCheckedContinuation { continuation in
                    lock.withLock { gate = continuation; holding = true }
                }
                step = inner
            }
            switch step {
            case .ok(let body): return reply(200, body)
            case .status(let code): return reply(code, "{}")
            case .hold: return reply(404, "{}")
            }
        }

        func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int { 0 }
    }
}
