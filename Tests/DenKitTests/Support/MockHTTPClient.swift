import Foundation
import Synchronization
@testable import DenKit

/// Deterministic `HTTPClient` for unit tests (TESTING §4). No real network, no
/// static state — Swift-6-clean and parallel-safe. Configure canned responses
/// keyed by URL substring, inject status codes / transport errors, and assert the
/// recorded request count (proves cache hits avoid a second request).
final class MockHTTPClient: HTTPClient, @unchecked Sendable {
    struct Stub: Sendable {
        var status: Int
        var body: Data
        var error: (any Error)?
        /// Extra response headers. Some behaviour is carried ONLY in a header — a 206's `Content-Range`,
        /// an addon's `X-Den-Degraded` — and is untestable without being able to set them.
        var headers: [String: String] = [:]

        static func ok(_ body: Data) -> Stub { Stub(status: 200, body: body, error: nil) }
        static func json(_ string: String, status: Int = 200) -> Stub {
            Stub(status: status, body: Data(string.utf8), error: nil)
        }
        static func status(_ code: Int, body: Data = Data()) -> Stub {
            Stub(status: code, body: body, error: nil)
        }
        static func failure(_ error: any Error) -> Stub {
            Stub(status: 0, body: Data(), error: error)
        }
        /// A partial response, as a byte-range read gets: 206 plus the `Content-Range` that carries the
        /// total size. `total` nil omits the header, which is the proxy that answers 206 and says nothing.
        static func partial(_ body: Data, from: Int, total: Int?) -> Stub {
            let range = total.map { "bytes \(from)-\(from + body.count - 1)/\($0)" }
                ?? "bytes \(from)-\(from + body.count - 1)/*"
            return Stub(status: 206, body: body, error: nil, headers: ["Content-Range": range])
        }
        func with(headers extra: [String: String]) -> Stub {
            var copy = self
            copy.headers.merge(extra) { _, new in new }
            return copy
        }
    }

    private struct StubSequence {
        let match: String
        var stubs: [Stub]
        var index: Int
    }
    private struct State {
        var stubs: [(match: String, stub: Stub)] = []
        var sequences: [StubSequence] = []
        var fallback: Stub = .json("{}")
        var requests: [URLRequest] = []
    }
    private let state = Mutex(State())

    init() {}

    /// Match requests whose URL contains `substring`.
    @discardableResult
    func on(_ substring: String, _ stub: Stub) -> MockHTTPClient {
        state.withLock { $0.stubs.append((substring, stub)) }
        return self
    }

    /// Return successive stubs for matching requests (last repeats) — for retry tests.
    @discardableResult
    func onSequence(_ substring: String, _ stubs: [Stub]) -> MockHTTPClient {
        state.withLock { $0.sequences.append(StubSequence(match: substring, stubs: stubs, index: 0)) }
        return self
    }

    /// Response used when no stub matches.
    @discardableResult
    func setFallback(_ stub: Stub) -> MockHTTPClient {
        state.withLock { $0.fallback = stub }
        return self
    }

    var requestCount: Int { state.withLock { $0.requests.count } }
    var requestedURLs: [String] { state.withLock { $0.requests.compactMap { $0.url?.absoluteString } } }
    var lastRequest: URLRequest? { state.withLock { $0.requests.last } }
    /// Every request made, in order — for assertions about HEADERS, which `requestedURLs` drops.
    var allRequests: [URLRequest] { state.withLock { $0.requests } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url?.absoluteString ?? ""
        let stub: Stub = state.withLock { s in
            s.requests.append(request)
            if let i = s.sequences.firstIndex(where: { url.contains($0.match) }) {
                let seq = s.sequences[i]
                let idx = min(seq.index, seq.stubs.count - 1)
                s.sequences[i].index = seq.index + 1
                return seq.stubs[idx]
            }
            return s.stubs.first { url.contains($0.match) }?.stub ?? s.fallback
        }
        if let error = stub.error { throw error }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://invalid")!,
            statusCode: stub.status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"].merging(stub.headers) { _, new in new }
        )!
        return (stub.body, response)
    }
}
