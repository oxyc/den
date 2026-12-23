import Foundation
import Synchronization
import Testing
@testable import DenKit

private final class FailureProtocol: URLProtocol, @unchecked Sendable {
    struct Captured: Sendable { let url: URL?; let body: Data }
    private static let state = Mutex((statuses: [Int](), requests: [Captured]()))

    static func reset(statuses: [Int]) { state.withLock { $0 = (statuses, []) } }
    static var requests: [Captured] { state.withLock { $0.requests } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailureProtocol.self]
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let status = Self.state.withLock { value -> Int in
            value.requests.append(.init(url: request.url, body: body))
            return value.statuses.isEmpty ? 204 : value.statuses.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4_096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4_096)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private struct FailureSchemaFixture: Decodable {
    let version: Int
    let source: String
    let fields: [String]
    let platforms: [String]
    let operations: [String]
    let kinds: [String]
    let outcomes: [String]
    let durationBuckets: [String]
    let routes: [String]
    let errorClasses: [String]
    let modules: [String]
    let maximalReport: FailureAudit.Event
    let maximalServiceTagBytes: Int
}

@Suite("Privacy-minimized failure reporting", .serialized)
struct FailureAuditTests {
    private let baseURL = URL(string: "https://edge.invalid/root/")!

    private func temporaryQueue() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("den-failure-audit-\(UUID().uuidString).json")
    }

    private func makeDelivery(queueURL: URL? = nil) -> FailureDelivery {
        FailureDelivery(baseURL: baseURL, platform: .appleTv, release: "1.2.3+4",
                        session: FailureProtocol.session(), queueURL: queueURL ?? temporaryQueue())
    }

    private func report(_ delivery: FailureDelivery, generation: UInt32? = 7) async {
        await delivery.report(.init(operation: .receipt, kind: .http, outcome: .terminal,
                                    route: .receiptAck, status: 503, generation: generation, attempt: 2,
                                    errorClass: .networkError, module: .app, uncaught: nil,
                                    durationBucket: nil, priorList: nil))
    }

    @Test("versioned Edge fixture guards the complete wire schema and retention bound")
    func wireShape() throws {
        let fixture = try Fixtures.decode(
            FailureSchemaFixture.self,
            from: "failure-report-schema-v2.json"
        )
        #expect(fixture.version == 2)
        #expect(fixture.source == "oxyc/den-edge@ad7cd403:src/diagnostics.rs")
        #expect(Set(FailureAudit.Platform.allCases.map(\.rawValue)) == Set(fixture.platforms))
        #expect(Set(FailureAudit.Operation.allCases.map(\.rawValue)) == Set(fixture.operations))
        #expect(Set(FailureAudit.Kind.allCases.map(\.rawValue)) == Set(fixture.kinds))
        #expect(Set(FailureAudit.Outcome.allCases.map(\.rawValue)) == Set(fixture.outcomes))
        #expect(Set(FailureAudit.DurationBucket.allCases.map(\.rawValue)) == Set(fixture.durationBuckets))
        #expect(Set(FailureAudit.Route.allCases.map(\.rawValue)) == Set(fixture.routes))
        #expect(Set(FailureAudit.ErrorClass.allCases.map(\.rawValue)) == Set(fixture.errorClasses))
        #expect(Set(FailureAudit.Module.allCases.map(\.rawValue)) == Set(fixture.modules))

        let event = fixture.maximalReport
        let data = try JSONEncoder().encode(event)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == Set(fixture.fields))
        #expect(data.count < FailureDelivery.maxBodyBytes)
        #expect(Set(object.keys).isDisjoint(with: [
            "url", "query", "filename", "path", "body", "text", "subtitle", "cookie", "profile", "grant",
            "library", "device", "token", "message", "stack", "log"
        ]))

        let priorList = try #require(event.priorList as Bool?)
        let serviceTag = [
            "platform:\(event.platform.rawValue)", "operation:\(event.operation.rawValue)",
            "kind:\(event.kind.rawValue)", "outcome:\(event.outcome.rawValue)",
            "correlation:\(event.correlation)", "release:\(try #require(event.release))",
            "route:\(try #require(event.route?.rawValue))", "status:\(try #require(event.status))",
            "generation:\(try #require(event.generation))", "attempt:\(try #require(event.attempt))",
            "errorClass:\(try #require(event.errorClass?.rawValue))",
            "module:\(try #require(event.module?.rawValue))", "frame:\(try #require(event.frame))",
            "uncaught:1", "durationBucket:\(try #require(event.durationBucket?.rawValue))",
            "priorList:\(priorList ? 1 : 0)",
        ].joined(separator: ",")
        #expect(serviceTag.utf8.count == fixture.maximalServiceTagBytes)
        #expect(fixture.maximalServiceTagBytes == 429)
    }

    @Test("crash markers retain only a closed signal/exception classification")
    func crashClassification() {
        #expect(StructuredCrashMarker.classify("signal:11\n") == .signal)
        #expect(StructuredCrashMarker.classify("uncaught:known\n") == .exception)
        // A legacy marker may contain paths and exception text; classification never returns either.
        #expect(StructuredCrashMarker.classify("fatal signal\n/private/path/File.swift") == .signal)
    }

    @Test("one terminal failure posts to the shared route and a duplicate inside 60 seconds is suppressed")
    func deliveryAndDedupe() async throws {
        FailureProtocol.reset(statuses: [204])
        let delivery = makeDelivery()
        await delivery.start()
        await report(delivery)
        await report(delivery)
        #expect(FailureProtocol.requests.count == 1)
        #expect(FailureProtocol.requests[0].url?.path == "/root/diagnostics/failure")
        let object = try #require(JSONSerialization.jsonObject(with: FailureProtocol.requests[0].body)
                                  as? [String: Any])
        let correlation = try #require(object["correlation"] as? String)
        #expect(UUID(uuidString: correlation)?.uuidString.lowercased() == correlation)
        #expect(await delivery.queuedCount == 0)
    }

    @Test("a prior-crash event reported immediately after configuration survives the asynchronous start")
    func reportBeforeStart() async {
        FailureProtocol.reset(statuses: [204])
        let delivery = makeDelivery()
        await report(delivery)
        #expect(FailureProtocol.requests.isEmpty)
        await delivery.start()
        #expect(FailureProtocol.requests.count == 1)
        #expect(await delivery.queuedCount == 0)
    }

    @Test("offline work is durable, retries once with its original correlation, then stops")
    func durableBoundedRetry() async throws {
        let queueURL = temporaryQueue()
        defer { try? FileManager.default.removeItem(at: queueURL) }
        FailureProtocol.reset(statuses: [503])
        let first = makeDelivery(queueURL: queueURL)
        await first.start()
        await report(first)
        #expect(await first.queuedCount == 1)
        let stored = try Data(contentsOf: queueURL)
        #expect(!String(decoding: stored, as: UTF8.self).contains("edge.invalid"),
                "the durable fence stores only a bounded destination fingerprint")
        let original = try #require(JSONSerialization.jsonObject(with: FailureProtocol.requests[0].body)
                                   as? [String: Any])
        await first.stop()

        FailureProtocol.reset(statuses: [503])
        let relaunched = makeDelivery(queueURL: queueURL)
        await relaunched.start()
        await report(relaunched)
        #expect(await relaunched.queuedCount == 1, "a relaunch must retain the pending event's dedupe window")
        await relaunched.resume() // foreground/reconnect advances the retained attempt
        // The first process spent attempt one. A failed relaunch attempt is the second and final one.
        #expect(await relaunched.queuedCount == 0)
        #expect(FailureProtocol.requests.count == 1)
        let request = try #require(FailureProtocol.requests.first)
        let retried = try #require(JSONSerialization.jsonObject(with: request.body)
                                  as? [String: Any])
        #expect(retried["correlation"] as? String == original["correlation"] as? String)
        #expect(!FileManager.default.fileExists(atPath: queueURL.path))
    }

    @Test("expected cancellation is not reported")
    func cancellationIsControlFlow() async {
        FailureProtocol.reset(statuses: [204])
        FailureAudit.configure(baseURL: baseURL, platform: .ios, session: FailureProtocol.session(),
                               queueURL: temporaryQueue())
        FailureAudit.report(operation: .navigation, kind: .cancelled)
        for _ in 0..<20 { await Task.yield() }
        #expect(FailureProtocol.requests.isEmpty)
    }

    @Test("an offline burst stays at sixteen events without a request storm")
    func queueBound() async throws {
        let queueURL = temporaryQueue()
        defer { try? FileManager.default.removeItem(at: queueURL) }
        FailureProtocol.reset(statuses: Array(repeating: 503, count: 30))
        let delivery = makeDelivery(queueURL: queueURL)
        await delivery.start()
        for generation in 0..<25 {
            await report(delivery, generation: UInt32(generation))
        }
        #expect(await delivery.queuedCount == FailureDelivery.maxPending)
        #expect(FailureProtocol.requests.count == 1, "the blocked head prevents an offline request storm")
        #expect(try Data(contentsOf: queueURL).count < 40_000)
        await delivery.stop()
    }

    @Test("a stopped owner fences retries from a replaced configuration")
    func replacementFence() async {
        FailureProtocol.reset(statuses: [503])
        let delivery = makeDelivery()
        await delivery.start()
        await report(delivery)
        await delivery.stop()
        await delivery.resume()
        #expect(await delivery.isActive == false)
        #expect(FailureProtocol.requests.count == 1)
    }

    @Test("a replacement server never inherits the prior destination's durable queue")
    func destinationReplacementFence() async {
        let queueURL = temporaryQueue()
        defer { try? FileManager.default.removeItem(at: queueURL) }
        FailureProtocol.reset(statuses: [503])
        let old = makeDelivery(queueURL: queueURL)
        await old.start()
        await report(old)
        await old.stop()

        FailureProtocol.reset(statuses: [204])
        let replacement = FailureDelivery(
            baseURL: URL(string: "https://replacement.invalid/")!, platform: .appleTv,
            release: "1.2.3+4", session: FailureProtocol.session(), queueURL: queueURL
        )
        await replacement.start()
        #expect(await replacement.queuedCount == 0)
        #expect(FailureProtocol.requests.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: queueURL.path))
    }

    @Test("invalid HTTP status is omitted rather than smuggling an unvalidated value")
    func invalidStatusIsAbsent() async throws {
        FailureProtocol.reset(statuses: [204])
        let delivery = makeDelivery()
        await delivery.start()
        await delivery.report(.init(operation: .session, kind: .http, outcome: .terminal, route: nil,
                                    status: 99, generation: nil, attempt: nil, errorClass: nil,
                                    module: nil, uncaught: nil, durationBucket: nil, priorList: nil))
        let object = try #require(JSONSerialization.jsonObject(with: FailureProtocol.requests[0].body)
                                  as? [String: Any])
        #expect(object["status"] == nil)
    }
}
