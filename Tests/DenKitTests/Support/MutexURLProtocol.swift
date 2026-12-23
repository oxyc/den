import Foundation
import Synchronization

/// `URLProtocol` mock for the rare test that must exercise a *real* `URLSession`
/// (TESTING §4). Mutex-backed (no data races), `@unchecked Sendable`. Each configuration it makes carries its own
/// handler, found through a token header only that configuration's sessions send, so suites using it can run
/// concurrently without answering each other's requests. Wire it through the **ephemeral** configuration it returns.
final class MutexURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let tokenHeader = "X-Mutex-URL-Protocol"
    private static let handlers = Mutex<[String: Handler]>([:])

    /// An ephemeral configuration whose requests all reach `handler`, and no other configuration's.
    static func configuration(_ handler: @escaping Handler) -> URLSessionConfiguration {
        let token = UUID().uuidString
        handlers.withLock { $0[token] = handler }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MutexURLProtocol.self]
        config.httpAdditionalHeaders = [tokenHeader: token]
        return config
    }

    /// An ephemeral session whose requests all reach `handler`.
    static func session(_ handler: @escaping Handler) -> URLSession {
        URLSession(configuration: configuration(handler))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: Self.tokenHeader)
        guard let token, let handler = Self.handlers.withLock({ $0[token] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
